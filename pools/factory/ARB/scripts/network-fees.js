'use strict';
const { ethers } = require('../contract_commands');
const ARB = '0x00000000000000000000000000000000000000C8';
const OP = '0x420000000000000000000000000000000000000F';
const ARB_ABI = new ethers.Interface(['function gasEstimateL1Component(address,bool,bytes) returns(uint64,uint256,uint256)']);
const OP_ABI = new ethers.Interface(['function getL1FeeUpperBound(uint256) view returns(uint256)', 'function getOperatorFee(uint256) view returns(uint256)']);
function adapter(chainId) {
    if (Number(chainId) === 42161) return 'arbitrum-nitro';
    if (Number(chainId) === 1) return 'ethereum-execution';
    if (Number(chainId) === 8453) return 'base-op-stack';
    throw Error('unreceived-chain-gas-adapter');
}
function envelopeSize({ chainId, to, data }) {
    // Conservative unsigned EIP-1559 envelope: full uint64 nonce, maximum
    // fee words and the 32M transaction gas ceiling used by these tools. The
    // actual local receipt gasUsed prices OP operator fees, not the envelope's
    // gasLimit. The OP oracle itself adds its signature-size padding.
    return ethers.dataLength(ethers.concat(['0x02', ethers.encodeRlp([
        ethers.toBeHex(chainId), '0xffffffffffffffff', ethers.toBeHex(ethers.MaxUint256),
        ethers.toBeHex(ethers.MaxUint256), ethers.toBeHex(32000000), ethers.getAddress(to), '0x', data, []
    ])]));
}
function quoteCalls(input) {
    const method = adapter(input.chainId), gasUsed = BigInt(input.gasUsed);
    if (gasUsed < 1n || gasUsed > 32000000n) throw Error('invalid-gas-used');
    const call = (to, iface, name, args) => ({ from: input.from, to, data: iface.encodeFunctionData(name, args) });
    if (method === 'ethereum-execution') return [];
    if (method === 'arbitrum-nitro') return [call(ARB, ARB_ABI, 'gasEstimateL1Component', [input.to, false, input.data])];
    return [call(OP, OP_ABI, 'getL1FeeUpperBound', [envelopeSize(input)]), call(OP, OP_ABI, 'getOperatorFee', [gasUsed])];
}
function receivedQuote(input, calls) {
    const method = adapter(input.chainId), expected = quoteCalls(input);
    if (!Array.isArray(calls) || calls.length !== expected.length || calls.some((r, i) => JSON.stringify(r.transaction) !== JSON.stringify(expected[i]))) throw Error('fee-quote-call-changed');
    if (method === 'ethereum-execution') return { adapter: method, wei: '0', calls };
    if (method === 'arbitrum-nitro') {
        const [units, baseFee, l1BaseFee] = ARB_ABI.decodeFunctionResult('gasEstimateL1Component', calls[0].response);
        if (units <= 0n || baseFee <= 0n || l1BaseFee <= 0n) throw Error('invalid-l1-quote');
        return { adapter: method, gasUnits: String(units), baseFee: String(baseFee), l1BaseFeeEstimate: String(l1BaseFee), wei: String(units * baseFee), calls };
    }
    const [l1] = OP_ABI.decodeFunctionResult('getL1FeeUpperBound', calls[0].response);
    const [operator] = OP_ABI.decodeFunctionResult('getOperatorFee', calls[1].response);
    if (l1 <= 0n || operator < 0n) throw Error('invalid-op-data-quote');
    return { adapter: method, unsignedSize: envelopeSize(input), l1Wei: String(l1), operatorWei: String(operator), wei: String(l1 + operator), calls };
}
async function quotePublication(input) {
    const calls = [];
    for (const tx of quoteCalls(input)) calls.push({ transaction: tx, response: await input.request('eth_call', [tx, ethers.toQuantity(input.blockNumber)]) });
    return receivedQuote(input, calls);
}
// Recompute saved quotes from their exact ABI calls and responses; metadata
// alone cannot promote an operating-cost report to received evidence.
function verifyPublication(row, input) {
    const result = receivedQuote(input, row.calls);
    if (JSON.stringify(result) !== JSON.stringify(row)) throw Error('fee-quote-evidence-changed');
    return result;
}
module.exports = { adapter, envelopeSize, quotePublication, verifyPublication, ARB_ABI, OP_ABI, ARB, OP };
