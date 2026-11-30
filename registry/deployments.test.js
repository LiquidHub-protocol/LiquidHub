// SPDX-License-Identifier: MIT

'use strict';

const assert = require('node:assert/strict');
const test = require('node:test');
const deployments = require('./deployments.json');

const CURRENT_REGISTRY_VERSION = 2;
const PLANNED_REGISTRY_VERSIONS = new Set([1, CURRENT_REGISTRY_VERSION]);

function validateManifest(manifest) {
    assert.equal(manifest.schemaVersion, 1);
    assert.ok(Array.isArray(manifest.registries));
    assert.ok(manifest.registries.length > 0);

    const chainIds = new Set();
    const networkNames = new Set();
    for (const entry of manifest.registries) {
        assert.equal(typeof entry.network, 'string');
        assert.notEqual(entry.network.trim(), '');
        assert.equal(networkNames.has(entry.network), false, `Duplicate network ${entry.network}`);
        networkNames.add(entry.network);
        assert.ok(Number.isSafeInteger(entry.chainId) && entry.chainId > 0);
        assert.equal(chainIds.has(entry.chainId), false, `Duplicate chain ID ${entry.chainId}`);
        chainIds.add(entry.chainId);
        assert.match(entry.explorerUrl, /^https:\/\//);
        assert.ok(entry.status === 'pending' || entry.status === 'deployed');

        if (entry.status === 'pending') {
            // Planned entries are not runtime deployments. Preserve existing
            // network announcements while allowing the Registry v2 launch.
            assert.ok(PLANNED_REGISTRY_VERSIONS.has(entry.registryVersion),
                'Unsupported planned registry version');
            assert.equal(entry.registryAddress, null);
        } else {
            assert.equal(entry.registryVersion, CURRENT_REGISTRY_VERSION,
                'Deployed registries must use the current Registry v2');
            assert.match(entry.registryAddress, /^0x[a-fA-F0-9]{40}$/);
            assert.notEqual(entry.registryAddress.toLowerCase(), `0x${'0'.repeat(40)}`);
        }
    }
}

function fixture(entry = {}) {
    return {
        schemaVersion: 1,
        registries: [{
            network: 'Arbitrum',
            chainId: 42161,
            registryAddress: null,
            explorerUrl: 'https://arbiscan.io',
            registryVersion: CURRENT_REGISTRY_VERSION,
            status: 'pending',
            ...entry,
        }],
    };
}

test('deployment manifest distinguishes planned networks from deployed Registry v2', () => {
    validateManifest(deployments);
});

test('Arbitrum launch declares Registry v2 without changing the JSON schema version', () => {
    assert.equal(deployments.schemaVersion, 1);
    const arbitrum = deployments.registries.find(entry => entry.chainId === 42161);
    assert.ok(arbitrum, 'Arbitrum launch entry is required');
    assert.equal(arbitrum.registryVersion, CURRENT_REGISTRY_VERSION);
});

test('Registry v2 accepts a nonzero deployed address with JSON schema v1', () => {
    validateManifest(fixture({
        status: 'deployed',
        registryAddress: '0x1111111111111111111111111111111111111111',
    }));
});

test('legacy planned networks stay pending with no deployment address', () => {
    validateManifest(fixture({ registryVersion: 1 }));
});

test('unsupported registry versions and deployed legacy registries are rejected', () => {
    for (const registryVersion of [0, 3, '2', null]) {
        assert.throws(() => validateManifest(fixture({ registryVersion })));
        assert.throws(() => validateManifest(fixture({
            registryVersion,
            status: 'deployed',
            registryAddress: '0x1111111111111111111111111111111111111111',
        })));
    }
    assert.throws(() => validateManifest(fixture({
        registryVersion: 1,
        status: 'deployed',
        registryAddress: '0x1111111111111111111111111111111111111111',
    })));
});

test('status and deployment address must remain consistent', () => {
    assert.throws(() => validateManifest(fixture({
        registryAddress: '0x1111111111111111111111111111111111111111',
    })));
    for (const registryAddress of [null, '0x', '0x' + '0'.repeat(40)]) {
        assert.throws(() => validateManifest(fixture({ status: 'deployed', registryAddress })));
    }
    assert.throws(() => validateManifest(fixture({ status: 'unknown' })));
});

test('schema changes and duplicate chain or network entries are rejected', () => {
    assert.throws(() => validateManifest({ ...fixture(), schemaVersion: 2 }));
    const repeatedChain = fixture();
    repeatedChain.registries.push({ ...repeatedChain.registries[0], network: 'Another network' });
    assert.throws(() => validateManifest(repeatedChain));
    const repeatedNetwork = fixture();
    repeatedNetwork.registries.push({ ...repeatedNetwork.registries[0], chainId: 8453 });
    assert.throws(() => validateManifest(repeatedNetwork));
});
