
# Quorum

**Decentralized Freelance Escrow and Dispute Resolution on Avalanche**

Quorum is a decentralized freelance platform designed to make payments between clients and freelancers safer and more transparent. It uses smart contracts to hold payments in escrow, release funds through milestones, and resolve disputes through community-based juror voting.

## Features

- **Milestone-Based Escrow:** Clients deposit funds into a smart contract before work begins.
- **Milestone Approval:** Freelancers submit completed work for client approval.
- **Payment Release:** Approved milestone payments are released through the smart contract.
- **Dispute Resolution:** Clients can raise disputes over submitted milestones.
- **Juror Voting:** Three selected jurors vote to determine the outcome of a dispute.
- **Juror Staking and Rewards:** Jurors stake AVAX and may earn rewards or face penalties based on dispute outcomes.

## How It Works

1. A client creates a job and defines its milestones.
2. The client deposits the required AVAX into the escrow contract.
3. The freelancer completes and submits a milestone.
4. The client reviews the work and approves it to release payment.
5. If a dispute occurs, the client can open a dispute.
6. Three selected jurors vote, and the smart contract resolves the dispute based on the voting result.

## Juror Reasons (optional)

A vote can carry a short reason: what the juror read and what decided it.

- **Hidden while voting.** `voteWithReason(id, forFreelancer, reasonHash)` stores only the sha-256 of the juror's reason record, so jurors can't copy each other.
- **Required or optional.** Off by default. The owner can call `setReasonsRequired(true)`; disputes opened after that only accept `voteWithReason`. A dispute keeps the rule it opened with.
- **Shown after resolution.** Once `resolve` runs, each juror publishes the record with `publishReason(disputeId, cid)`. The dispute card shows each reason with a check against the hash committed with the vote, so the losing side sees why and nobody can change a reason afterwards.
- **Where the record lives.** The page keeps it in the juror's browser and downloads a copy when voting. To publish, set `NIRIUM_AUDIT_URL` in `index.html` (off by default) and the record is pinned through Nirium Audit Trail, free during beta, checkable at `nirium.xyz/verify`. Or leave it empty and paste the CID of the file pinned anywhere else.

## Technology Stack

- Solidity
- Hardhat
- JavaScript
- HTML
- CSS
- ethers.js
- Avalanche Fuji Testnet

## Project Links

- **Live Demo:** https://quorum-hackathon.netlify.app/
- **Network:** Avalanche Fuji Testnet
- **Smart Contract:** `0x09c37C23D194cbb12f38d34B7907Ae5f964dbE8a`
- **Contract Explorer:** https://testnet.snowtrace.io/address/0x09c37C23D194cbb12f38d34B7907Ae5f964dbE8a

## Running Locally

### 1. Clone the Repository

```bash
git clone https://github.com/Sanan-908/Quorum.git
cd Quorum
```
### 2. Install Dependencies

```bash
npm install
```

### 3. Run Tests

```bash
npx hardhat test
```

### 4. Open the Frontend

Open `index.html` in your browser.

Make sure your wallet is connected to Avalanche Fuji Testnet.

## Project Status

Quorum is currently a testnet prototype developed for a hackathon. It is intended for demonstration and testing, not production use.

## Disclaimer

Use testnet AVAX only. The smart contract has not been audited for production deployment.
