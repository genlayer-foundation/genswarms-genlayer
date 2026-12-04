// Generates test/vectors/genlayer_js_2.2.0.json from genlayer-js itself.
//
//   cd scripts/vectors && npm install && node gen_vectors.mjs > ../../test/vectors/genlayer_js_2.2.0.json
//
// Three kinds of vectors:
//   1. calldata   — abi.calldata.encode(value) for a spread of values
//   2. txdata     — the bytes genlayer-js puts in `txCalldata` for calls and deploys
//   3. signed     — a full signed EVM transaction produced by client.writeContract /
//                   client.deployContract against a local mock JSON-RPC (no network,
//                   throwaway well-known dev key). The Elixir side rebuilds the same
//                   signed bytes from the same inputs.
//   4. gen_call   — the exact JSON-RPC params readContract sends.
//   5. message_allocations — explicit `fees.messageAllocations`: the nodes
//                   normalizeMessageFeeAllocations produces, and a signed write carrying them.
import http from "node:http";
import {
  createClient, createAccount, abi, normalizeMessageFeeAllocations, encodeExternalMessageFeeParams,
  MESSAGE_ALLOCATION_ROOT_PARENT_INDEX, CALL_KEY_WILDCARD,
} from "genlayer-js";
import { testnetBradbury } from "genlayer-js/chains";
import { CalldataAddress } from "genlayer-js/types";
import { toHex, toRlp, keccak256 } from "viem";

const { encode, makeCalldataObject, decode } = abi.calldata;
const hex = (u8) => toHex(u8);
const serialize = (items) => toRlp(items.map((x) => toHex(x)));

// A well-known public dev key (anvil/hardhat account #1). Never funded on any live network.
const DEV_KEY = "0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d";
const ADDR = (b) => new CalldataAddress(Uint8Array.from(Buffer.from(b.slice(2), "hex")));

// JSON cannot carry bigint / bytes / Map / address: tag them.
const tag = (v) => {
  if (v === null) return { t: "null" };
  if (typeof v === "boolean") return { t: "bool", v };
  if (typeof v === "number" || typeof v === "bigint") return { t: "int", v: v.toString() };
  if (typeof v === "string") return { t: "str", v };
  if (v instanceof Uint8Array) return { t: "bytes", v: hex(v) };
  if (v instanceof CalldataAddress) return { t: "addr", v: hex(v.bytes) };
  if (Array.isArray(v)) return { t: "list", v: v.map(tag) };
  if (v instanceof Map) return { t: "map", v: [...v.entries()].map(([k, x]) => [k, tag(x)]) };
  return { t: "map", v: Object.entries(v).map(([k, x]) => [k, tag(x)]) };
};

const values = [
  null, true, false, 0, 1, 7, 127, 128, 255, 300, 16384, -1, -8, -129,
  2n ** 64n, 2n ** 200n - 1n, -(2n ** 100n),
  "", "hello", "ünïcödé ✓", "a".repeat(200),
  new Uint8Array([]), new Uint8Array([0, 1, 2, 255]),
  [], [1, "x", null, [true]],
  {}, { b: 1, a: 2 }, { "": "m", args: [1] }, { z: 1, "é": 2, A: 3, aa: 4, a: 5 },
  new Map([["k", new Uint8Array([9])]]),
  ADDR("0x00000000000000000000000000000000000000ff"),
  { nested: { list: [{ x: 1n }, "y"], n: -5 } },
];

const calldata = values.map((v) => ({ value: tag(v), encoded: hex(encode(v)) }));

// Round-trip decode samples (what gen_call results look like)
const decoded = [
  { status: "ACTIVE", outcome: null, attempts: 2n, outcomes: ["Yes", "No"] },
  [1n, "two", new Uint8Array([3])],
].map((v) => ({ value: tag(v), encoded: hex(encode(v)) }));

// IntelligentOracle v2 call shapes (method names kept from the source oracle).
const calls = [
  ["resolve_with_attempt", ["https://example.com/evidence/1", "attempt-1"], undefined],
  ["get_dict", [], undefined],
  ["get_status", [], undefined],
  ["get_attempt_count", [], undefined],
  ["get_attempt", [0], undefined],
  ["set_anchor", ["https://example.com/anchor"], undefined],
  ["check", ["https://example.com/page", "The page states the final score"], undefined],
  ["with_kwargs", [1], { flag: true, name: "n" }],
  ["only_kwargs", [], { x: 1 }],
];
const txdata = [];
for (const [fn, args, kwargs] of calls) {
  for (const leaderOnly of [false, true]) {
    const genvm = encode(makeCalldataObject(fn, args, kwargs));
    txdata.push({
      kind: "call",
      method: fn,
      args: args.map(tag),
      kwargs: kwargs ? tag(kwargs) : null,
      leader_only: leaderOnly,
      genvm_calldata: hex(genvm),
      tx_calldata: serialize([genvm, leaderOnly]),
    });
  }
}
const code = new TextEncoder().encode("# { \"Depends\": \"py-genlayer:test\" }\nfrom genlayer import *\n");
for (const [args, kwargs] of [[[], undefined], [["Will it rain?", ["Yes", "No"], 3], undefined], [[1], { owner: "x" }]]) {
  const genvm = encode(makeCalldataObject(undefined, args, kwargs));
  txdata.push({
    kind: "deploy",
    code: hex(code),
    args: args.map(tag),
    kwargs: kwargs ? tag(kwargs) : null,
    leader_only: false,
    genvm_calldata: hex(genvm),
    tx_calldata: serialize([code, genvm, false]),
  });
}

// ── signed transactions via a mock JSON-RPC ─────────────────────────────────────
const captured = [];
const genCalls = [];
const NONCE = 7;
const GAS_PRICE = 100000000n; // 0.1 gwei
const server = http.createServer((req, res) => {
  let body = "";
  req.on("data", (c) => (body += c));
  req.on("end", () => {
    const msg = JSON.parse(body);
    const batch = Array.isArray(msg) ? msg : [msg];
    const out = batch.map((m) => ({ jsonrpc: "2.0", id: m.id, result: answer(m) }));
    res.setHeader("content-type", "application/json");
    res.end(JSON.stringify(Array.isArray(msg) ? out : out[0]));
  });
});
const consensusMain = testnetBradbury.consensusMainContract.address;
const NEW_TX_TOPIC = keccak256(toHex("NewTransaction(bytes32,address,address)"));
let lastHash = null;
function answer(m) {
  switch (m.method) {
    case "eth_chainId": return toHex(testnetBradbury.id);
    case "eth_getTransactionCount": return toHex(NONCE);
    case "eth_gasPrice": return toHex(GAS_PRICE);
    case "eth_sendRawTransaction":
      captured.push(m.params[0]);
      lastHash = keccak256(m.params[0]);
      return lastHash;
    case "eth_getTransactionReceipt":
      return {
        transactionHash: m.params[0], status: "0x1", blockNumber: "0x10", blockHash: "0x" + "11".repeat(32),
        transactionIndex: "0x0", from: "0x" + "00".repeat(20), to: consensusMain, cumulativeGasUsed: "0x1",
        gasUsed: "0x1", effectiveGasPrice: toHex(GAS_PRICE), contractAddress: null, logsBloom: "0x" + "00".repeat(256), type: "0x0",
        logs: [{
          address: consensusMain, blockNumber: "0x10", blockHash: "0x" + "11".repeat(32), transactionHash: m.params[0],
          transactionIndex: "0x0", logIndex: "0x0", removed: false, data: "0x",
          topics: [NEW_TX_TOPIC, "0x" + "ab".repeat(32), "0x" + "00".repeat(12) + "cd".repeat(20), "0x" + "00".repeat(32)],
        }],
      };
    case "eth_blockNumber": return "0x10";
    case "gen_call": {
      genCalls.push(m.params[0]);
      return { data: hex(encode({ status: "ACTIVE", n: 3n })).slice(2), status: { code: 0, message: "" } };
    }
    default: throw new Error("unmocked " + m.method);
  }
}
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const endpoint = `http://127.0.0.1:${server.address().port}`;
const account = createAccount(DEV_KEY);
const client = createClient({ chain: testnetBradbury, endpoint, account });

const distribution = {
  leaderTimeunitsAllocation: 100n, validatorTimeunitsAllocation: 200n, appealRounds: 1n,
  executionBudgetPerRound: 500000n, executionConsumed: 0n, totalMessageFees: 0n,
  rotations: [3n, 3n], maxPriceGenPerTimeUnit: 12n, storageFeeMaxGasPrice: 34n, receiptFeeMaxGasPrice: 56n,
};
const fees = { distribution, feeValue: 123456789012345678n };
const recipient = "0x1111111111111111111111111111111111111111";
const validUntil = 1900000000n;
const GAS = 3000000n;

const writeTxId = await client.writeContract({
  address: recipient, functionName: "resolve_with_attempt", args: ["https://example.com/evidence/1", "attempt-1"],
  value: 0n, validUntil, fees, gas: GAS,
});
const deployTxId = await client.deployContract({
  code, args: ["Will it rain?", ["Yes", "No"], 3], validUntil, fees, gas: GAS,
});
// Explicit message allocations: an external message with every default, an internal
// child of it with every field set, and a root internal message with every default. totalMessageFees counts external and root-parent
// budgets (what estimateTransactionFees derives); the caller passes it explicitly here.
const allocationInputs = [
  { messageType: 0, recipient: "0x2222222222222222222222222222222222222222", budget: 5000n,
    feeParams: encodeExternalMessageFeeParams({ gasLimit: 200000n, maxGasPrice: 1000000000n }) },
  { messageType: 1, recipient: "0x3333333333333333333333333333333333333333", budget: 7000n,
    onAcceptance: false, parentIndex: 0n, callKey: "0x" + "00".repeat(32), feeParams: "0x1234" },
  { messageType: 1, recipient: "0x4444444444444444444444444444444444444444", budget: 1000n },
];
const msgDistribution = { ...distribution, totalMessageFees: 6000n };
const msgFees = { distribution: msgDistribution, feeValue: 123456789012351678n, messageAllocations: allocationInputs };
const msgWriteTxId = await client.writeContract({
  address: recipient, functionName: "resolve_with_attempt", args: ["https://example.com/evidence/1", "attempt-1"],
  value: 0n, validUntil, fees: msgFees, gas: GAS,
});
const readResult = await client.readContract({ address: recipient, functionName: "get_dict", args: [] });
server.close();

const signed = {
  private_key: DEV_KEY,
  sender: account.address,
  chain_id: testnetBradbury.id,
  consensus_main: consensusMain,
  nonce: NONCE,
  gas_price: GAS_PRICE.toString(),
  gas: GAS.toString(),
  valid_until: validUntil.toString(),
  num_of_initial_validators: testnetBradbury.defaultNumberOfInitialValidators,
  max_rotations: testnetBradbury.defaultConsensusMaxRotations,
  fees: {
    fee_value: fees.feeValue.toString(),
    distribution: Object.fromEntries(Object.entries(distribution).map(([k, v]) => [k, Array.isArray(v) ? v.map(String) : v.toString()])),
  },
  write: { recipient, method: "resolve_with_attempt", args: ["https://example.com/evidence/1", "attempt-1"], raw: captured[0], tx_id: writeTxId },
  deploy: { code: hex(code), args: tag(["Will it rain?", ["Yes", "No"], 3]).v, raw: captured[1], tx_id: deployTxId },
};

const gen_call = { params: genCalls[0], result_decoded: tag(readResult) };

const str = (v) => (typeof v === "bigint" ? v.toString() : v);
const message_allocations = {
  root_parent_index: MESSAGE_ALLOCATION_ROOT_PARENT_INDEX.toString(),
  call_key_wildcard: CALL_KEY_WILDCARD,
  external_fee_params: { gas_limit: "200000", max_gas_price: "1000000000", encoded: allocationInputs[0].feeParams },
  inputs: allocationInputs.map((a) => Object.fromEntries(Object.entries(a).map(([k, v]) => [k, str(v)]))),
  normalized: normalizeMessageFeeAllocations(allocationInputs).map((a) =>
    Object.fromEntries(Object.entries(a).map(([k, v]) => [k, str(v)]))),
  write: {
    recipient, method: "resolve_with_attempt", args: ["https://example.com/evidence/1", "attempt-1"],
    fee_value: msgFees.feeValue.toString(),
    distribution: Object.fromEntries(Object.entries(msgDistribution).map(([k, v]) => [k, Array.isArray(v) ? v.map(String) : v.toString()])),
    raw: captured[2], tx_id: msgWriteTxId,
  },
};

console.log(JSON.stringify({ generator: "genlayer-js 2.2.0", calldata, decoded, txdata, signed, gen_call, message_allocations }, null, 1));
