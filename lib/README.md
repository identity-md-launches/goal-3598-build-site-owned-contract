# Local dependencies

All Solidity dependencies are ordinary vendored source files, not git submodules.
No network access or dependency installation is needed for `forge test --offline`
once Solidity 0.8.26 is available in Foundry's compiler cache.

- OpenZeppelin Contracts v5.0.2, commit
  `dbb6104ce834628e473d2173bbc9d47f81a9eec3`:
  <https://github.com/OpenZeppelin/openzeppelin-contracts/tree/dbb6104ce834628e473d2173bbc9d47f81a9eec3>.
  ERC721, Base64 and their transitive Solidity imports are included unchanged,
  with the upstream MIT license. SafeERC20 and ReentrancyGuard (and their imports)
  are also provided for the composing Intake/round targets. There is no ERC-20
  token implementation. The receipt itself uses only ERC721, Base64 and Strings.
- forge-std v1.9.7, commit `77041d2ce690e692d6e03cc812b57d1ddaa4d505`:
  <https://github.com/foundry-rs/forge-std/tree/77041d2ce690e692d6e03cc812b57d1ddaa4d505>.
  The upstream `src/**/*.sol` files and MIT/Apache licenses are included unchanged.
  Used only by tests; no production contract imports forge-std.

Imports are configured in `foundry.toml`; there is no remappings.txt requirement.
