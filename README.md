# changeme

Visitors pay in IMD to shape a website together. A paid wish mints one transferable **changeme (CHANGE)** NFT that permanently records its author, round and text. The contract orders builds through IdentityMD Intake on Ethereum mainnet. The shell at `changeme.imd.site` presents the rendered site with a light blue (`#BFE3FF`) changeme bar and a chat panel for wishes and version history.

## Contract interface

Amounts are raw IMD units (18 decimals). Addresses and action names are public constants. The send-now quote is live. For example, a quote of `500000000000000000` means 0.5 IMD.

| Call | Behavior |
| --- | --- |
| `nextBuildQuote()` | Action and live price. Zero means the action is unavailable. The action is open until the first authenticated job is recorded, then continue. |
| `sendNow(wish, maxPrice)` | While idle, buy a single-wish build at the current price, bounded by `maxPrice`. Returns round ID, token ID and Intake request ID. This path can run while a shared round is queued. |
| `fund(wish, amount)` | Deposit the exact amount, at least 0.1 IMD, into the shared tail round. Returns round and token IDs. While idle, automatically orders the queue head if it can pay the live price. |
| `dispatch(roundId, maxShortfall)` | While idle, order the current queue head. Use zero to spend only existing deposits. A sponsor can authorize the exact shortfall up to a spending cap. |
| `cancelQueued(roundId)` | A day after the current head received its first wish, release it for refunds if the action is unavailable or deposits fall short of the live price. After seven days any head can be released without querying Intake. The next round retains its deposits and queue position. |
| `refundable(tokenId)`, `claimRefund(tokenId)` | Read and release unused principal. Anyone can trigger payment to the original contributor, including after transfer of the NFT. |
| `confirmVersion(requestId, resultJson)` | Submit the exact document named by the active attempt's `BuildDelivered` event. The hash, completed status, project and unique job ID are checked. Returns the new version ID, or zero if only the job was recorded. |
| `retry(requestId, maxPrice)` | At least 24 hours after the current attempt was ordered, pay the full live price to retry its exact wishes. Returns the replacement request ID. |
| `skip(roundId)` | At least 24 hours after the round's first order, release it without payment or an Intake call. The first deadline persists through retries. |

Wishes are 1–160 bytes of lowercase letters, digits, spaces and `. , ! ? ' - : ; ( )`, with at least one non-space character. The adapter quotes each as visitor text inside the fixed website brief. Every accepted wish gets a receipt, even if a queued round is later cancelled. Dispatch sponsorship and retries pay for a job using existing wishes.

Shared rounds are FIFO and hold up to 40 wishes. A full head below the current price can be sponsored or cancelled after its deadline. A price drop can leave overfill. Initial orders consume principal in deposit order up to the live price. Remaining principal becomes claimable immediately. A cancellation makes each deposit fully claimable. A failed job's Intake charge is final. Retry sponsors fund the full replacement, and deposits in later rounds remain available to those rounds. The contract measures payment and uses the Intake's exact price as allowance, which must be consumed in the same transaction. A previous wallet approval cannot increase a charge beyond the amount or cap in the current call. `reservedIMD()` is queued principal plus unclaimed refunds. Direct IMD transfers create no receipts or claims and are excluded from all rounds.

## Shell and history

- Read `busy()`, `activeRoundId()`, `queueHead()`, `queueTail()` and `round(id)` for progress and recovery. Round IDs start at 1. Each round lists its receipt IDs in message order. Read `receipt(tokenId)` for the original author and wish. Use `Contribution` and `WishReceiptMinted` to index new entries.
- `AttemptStarted` and `AttemptClosed` link the round to each Intake request. Join `attempts(requestId)` with `buildOf(requestId)` and the adapter's `BuildOrdered`, `BuildDelivered`, `BuildFailed` and `BuildRecorded` events. A late callback can add outcome data to a superseded attempt, while only the current attempt can be confirmed. Duplicate callbacks revert within the Intake's isolated callback, and duplicate confirmations revert without changing state.
- For continuation, use `newestJobId()`, `newestJobRequest()` and `projectId()`. For display, use `latestVersionId()` and `version(id)`, or index `VersionPublished`. Each version contains its own round, request and immutable ENS contenthash snapshot. Use the round's receipt IDs for that version's chat. The previous version remains available through pending, failed or skipped builds.
- Decode the IPFS CID from the version's ERC-1577 contenthash and frame `https://imd-ipfs.xyz/ipfs/{CID}/` in a sandboxed iframe without `allow-same-origin`. Keep wallet connection in the changeme bar. The generated site brief excludes signing prompts, credential fields and wallet code. [ERC-1577](https://eips.ethereum.org/EIPS/eip-1577)

The adapter authenticates the job result bytes. The website CID comes from the ENS contenthash of `made-by-chat.identitymd.eth` and is saved when it differs from the record read before the attempt. If ENS is unavailable or unchanged, wait up to a day from delivery for publication, then the job can be recorded on its own and the previous display remains. The contract reads the ENSv1 registry and a direct resolver record encoded as IPFS CIDv1 with a SHA-256 dag-pb or raw digest. [ENS registry](https://docs.ens.domains/registry/ens/) · [Intake evidence](docs/intake.md)

## Release

1. Run the offline checks below. Have an independent reviewer examine the composed contract, its dependencies and the publication trust model. Fix all high and medium findings and revalidate before deploying.
2. Deploy `src/Changeme.sol:Changeme` once on Ethereum mainnet with no constructor arguments. Verify deployed runtime against the reviewed source and compiler settings and publish the ABI and address for the shell. Build the shell against that address, using a public RPC for reads.
3. Check the deployed code, ERC-721 metadata, live IMD prices for both actions, and initial empty state. Confirm the ENS name uses a direct resolver and supported contenthash format, then verify the publisher's update order and the gateway's iframe behavior on the requester's round one.

`foundry.toml` pins solc 0.8.26 with `offline = true` and auto-detection off, so the compiler must already be installed before the offline commands below can run (for example, `svm install 0.8.26` or one online `forge build`). Otherwise forge stops with "can't install missing solc 0.8.26 in offline mode".

```sh
forge build --offline --sizes
forge test --offline
forge test --offline --match-path test/rounds/Changeme.t.sol
forge fmt --check src/Changeme.sol test/rounds/Changeme.t.sol
```

### Requester's first round

After the reviewed deployment and shell are live, verify the mainnet contract address, ensure `roundCount() == 0`, read `nextBuildQuote()`, and choose a short wish. The following are unexecuted examples for the requester's wallet. The quote and the contract address come from the verified deployment and live read.

```text
Send now
  IMD.approve(changemeAddress, livePrice)
  Changeme.sendNow("make the sky drift slowly", livePrice)

Shared alternative
  IMD.approve(changemeAddress, 100000000000000000)
  Changeme.fund("add paper clouds", 100000000000000000)
```

Watch `AttemptStarted` for the paid request, then fetch the raw bytes at `BuildDelivered.uri`. Check their keccak256 hash against `BuildDelivered.resultHash`, verify the expected ENS content update, and pass the unmodified bytes to `confirmVersion`. Check the version CID in the public iframe, the receipt metadata and wish attribution, and the next parent from `newestJobId()`. Compare the live callback outcome and gas with the mock checks. These observations depend on a deployed contract and the requester's first paid order.

### Evidence still needed on mainnet

The Intake result format seen so far authenticates the job and its result document. It provides no cryptographic link between a particular job and the mutable ENS record. A late off-chain publication from a skipped attempt or another ENS update in the same interval can be picked up as the current attempt's snapshot. Compare the publisher's transaction and timing with the job result when validating live publication. Historical snapshots remain stable, and gateway availability depends on continued IPFS pinning. Skipping or retrying releases the on-chain lock without cancelling work in the swarm. Continuations use the newest **confirmed** job because skipped or silent work may have no authenticated usable job ID. Validate the exact production continuation envelope and publisher timing on the first requester-driven continuation. All orders exercised in this repository's tests use offline mocks.

Local Slither triage for independent review. The balance-delta reports cover the intentional checks across token and Intake calls. All controller funding and recovery entry points share one reentrancy lock, and Intake callbacks only change the adapter's outcome for a pending request. Strict equality on queue IDs compares internal indices and the zero sentinel. The inherited `_scan` assembly uses Yul's `shl(shift, value)` order to construct the high-byte mask. The inherited `_uint` loop starts with Solidity's zero-initialized length.
