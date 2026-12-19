'use strict';

// Enforce the Brotli fix (CVE-2026-111497) on each supported line and
// the V8 JSON.parse fix (CVE-2026-143945) on Node.js 26.
const MINIMUM = Object.freeze({ 22: [23, 4], 24: [22, 1], 26: [15, 1] });
function assertPatchedNode(version = process.versions.node, bun = process.versions.bun) {
  const match = /^(\d+)\.(\d+)\.(\d+)$/.exec(version || '');
  const [, major, minor, patch] = match || [];
  const minimum = MINIMUM[major];
  if (bun || !minimum || Number(minor) < minimum[0]
    || (Number(minor) === minimum[0] && Number(patch) < minimum[1])) {
    throw new Error('Unsupported runtime: use patched Node.js 22.23.4+, 24.22.1+ or 26.15.1+ (CVE-2026-111497 / CVE-2026-143945). Bun is not a validated LiquidHub runtime.');
  }
}
if (require.main === module) { assertPatchedNode(); console.log(`Patched Node.js runtime: ${process.versions.node}`); }
module.exports = { assertPatchedNode };
