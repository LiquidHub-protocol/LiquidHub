'use strict';
const fs = require('node:fs');
const path = require('node:path');
const contracts = ['GovernanceTimeHistory','GovernanceCheckpointJournal','MultichainExposureHub','GovernanceChainActivationGate','CanonicalFinalityStore','GovernanceMultichainFactory','FinalizedCheckpointReceiver','GovernanceEligibilityMirror','EthereumFinalityOracle','RollupStateOracle','GovernanceProofChainReceiver','GovernanceCommandJournal','GovernanceAdmissionRegistry', 'PoolExternalAddressReview', 'FinalizedStateProofVerifier', 'TechnicalGovernance', 'GovernanceMembership', 'GovernanceExposureJournal', 'PoolCatalogue', 'GovernanceFeeRebate', 'ElectorateSnapshots','GovernanceCapitalSnapshots', 'GovernanceCapitalSnapshotBuilder', 'GovernanceChainGateway', 'GovernanceChainReceiver', 'GovernanceRemoteIncidentEmitter', 'GovernanceExecutionLib', 'GovernanceCatalogueSafetyLib', 'GovernanceBallotLib', 'ObjectivePoolSafety', 'LPPrincipalWitness'];
const extensionArtifacts={
  RemotePoolCoordinator:['../../factory/ARB','RemotePoolCoordinator'],
  RemoteTreasuryInstallationGuard:['../../factory/ARB','GovernanceTreasuryInstallationGuard'],
  RemoteInstallationBook:['../../factory/ARB','RemoteInstallationBook'],RemoteNetworkValidation:['../../factory/ARB','RemoteNetworkValidation'],RemoteInstallationValidation:['../../factory/ARB','RemoteInstallationValidation'],
  GovernanceExtensionRegistry:['.','GovernanceExtensionRegistry'],ReceivedCodeIdentity:['.','ReceivedCodeIdentity'],GovernanceTreasuryInstallationGuard:['.','GovernanceTreasuryInstallationGuard'],
  GovernanceNetworkAdmissions:['../../factory/ARB','GovernanceNetworkAdmissions'],RemoteMirrorDeployer:['../../factory/ARB','GovernanceNetworkAdmissions'],GovernanceRemoteFamilyMirror:['../../factory/ARB','GovernanceRemoteFamilyMirror'],
  GovernanceNetworkPolicyBook:['../../factory/ARB','GovernanceNetworkPolicyBook'],
  CompanyRemoteFamilyPolicy:['../../factory/ARB','CompanyRemoteFamilyPolicy'],
  RemoteFamilyMirrorConstructor:['../../factory/ARB','RemoteFamilyMirrorConstructor'],
  CanonicalComponentDeployer:['.','CanonicalComponentDeployer'],CanonicalComponentProof:['.','CanonicalComponentProof'],
};
contracts.push(...Object.keys(extensionArtifacts));
function exportAbis(root = __dirname) {
  const abis = {};
  for (const name of contracts) {
    const [project,file]=extensionArtifacts[name]||['.',name];
    const artifact = JSON.parse(fs.readFileSync(path.join(root,project, 'out', `${file}.sol`, `${name}.json`), 'utf8'));
    abis[name] = artifact.abi;
  }
  let votingArtifact = path.join(root, '../../depositor-voting/out/DepositorVoting.sol/DepositorVoting.json');
  if (!fs.existsSync(votingArtifact)) votingArtifact = path.join(root, '../../factory/ARB/out/DepositorVoting.sol/DepositorVoting.json');
  if (fs.existsSync(votingArtifact)) abis.DepositorVoting = JSON.parse(fs.readFileSync(votingArtifact, 'utf8')).abi;
  const factoryFile=path.join(root,'../../factory/ARB/abi.json');
  if(fs.existsSync(factoryFile))Object.assign(abis,JSON.parse(fs.readFileSync(factoryFile,'utf8')));
  fs.writeFileSync(path.join(root, 'abi.json'), JSON.stringify(abis, null, 2) + '\n');
  return abis;
}
if (require.main === module) exportAbis();
module.exports = { exportAbis, contracts };
