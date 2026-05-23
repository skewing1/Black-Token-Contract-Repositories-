# Black Token — Smart Contract Architecture (v5)

The on-chain system for XOG deal subscription, royalty distribution, and
per-deal governance, aligned with the design locked in across our iterations.

## Core principle

**Stake = permanent commitment.** When an investor subscribes XOG into a
deal, those XOG are burned forever. The investor receives a soulbound NFT
representing their working-interest position. There is no unstake function.

The investor's value flows from three sources:
1. Year-1 tax deductions (IDC, TDC bonus depreciation, depletion)
2. Ongoing royalty XOG distributions while the well produces
3. Sale proceeds if the position-NFT-holders vote to sell the well

## Contracts

```
┌────────────────────────────────────────────────────────────┐
│  XOG (ERC-20)                                              │
│  - 1B hard cap, 200M initial to treasury                   │
│  - Burned on subscribe (never minted back)                 │
│  - ERC-1404 lite: sanctions, pause, force-transfer         │
│  - Rate-limited mint (50M/30d, can only TIGHTEN)          │
└────────────────────────────────────────────────────────────┘
              │                            ▲
              │ burnForDeal               │ distribute royalties
              ▼                            │ (treasury market-buys)
┌────────────────────────────────────────────────────────────┐
│  Deal (per offering)                                       │
│  - subscribe()  → burns XOG, mints PositionNFT             │
│  - depositRoyaltyXog()  ← treasury feeds USD→OTC→XOG       │
│  - claimRoyalty()  → holder pulls accumulated XOG           │
│  - propose() / vote() / execute()  → on-chain governance   │
│  - workoverContribute()  → capital call mechanic           │
│  - claimSaleProceeds()  → sale payout, burns NFT           │
│  - claimFinalRoyaltiesOnAbandonment()  → abandonment exit  │
└────────────────────────────────────────────────────────────┘
              │ mints / burns / expands
              ▼
┌────────────────────────────────────────────────────────────┐
│  PositionNFT (one per Deal)                                │
│  - Soulbound ERC-721, ERC-5192 compliant                   │
│  - Stores per-position: USD contributed, XOG burned,        │
│    timestamps, active flag                                  │
│  - Force-transfer only via COMPLIANCE_ROLE (estate, court)  │
└────────────────────────────────────────────────────────────┘

┌────────────────────────────────────────────────────────────┐
│  Eligibility gates (checked at subscribe + workover)        │
│  ┌──────────────────────┐  ┌──────────────────────────┐   │
│  │ MembershipRegistry   │  │ KYCRegistry              │   │
│  │ Paid fee → soulbound │  │ Verified + accredited    │   │
│  │ credential (ERC-721) │  │ status by jurisdiction   │   │
│  └──────────────────────┘  └──────────────────────────┘   │
└────────────────────────────────────────────────────────────┘

┌────────────────────────────────────────────────────────────┐
│  XogPriceOracle                                             │
│  - 8-decimal XOG/USD reference                             │
│  - Admin-pushed for launch, Uniswap V3 TWAP later          │
│  - 10% per-update cap, 1hr max staleness                   │
└────────────────────────────────────────────────────────────┘

┌────────────────────────────────────────────────────────────┐
│  DealFactory                                                │
│  - createDeal() deploys Deal + dedicated PositionNFT       │
│  - Wires DEAL_ROLE on NFT to the new Deal address          │
│  - Maintains registry of all live deals                    │
└────────────────────────────────────────────────────────────┘
```

## End-to-end flow for one deal

```
1. ADMIN: Calls DealFactory.createDeal() from the New Deal wizard.
   → Deploys Deal + PositionNFT bound together.
   → DealCreated event fires; UI picks up the new deal address.

2. INVESTOR: Pays membership fee via MembershipRegistry.purchaseMembership().
   → Receives soulbound credential NFT.

3. INVESTOR: Completes Persona/Sumsub KYC off-chain.
   → Verifier role calls KYCRegistry.setVerification(accredited=true).

4. INVESTOR: Buys XOG on Uniswap or directly from treasury.

5. INVESTOR: Approves Deal contract for XOG, then calls Deal.subscribe(xogAmount).
   → Membership + KYC + accreditation checked.
   → Oracle queried for XOG/USD price.
   → USD-equivalent computed (must be ≥ $100k min, ≤ project max).
   → XOG.burnForDeal() — XOG permanently destroyed.
   → PositionNFT minted to investor with USD contribution + XOG burned recorded.
   → Subscribed and TaxAllocation events fire.

6. ADMIN/Anyone: After fundingDeadline, calls Deal.finalizeFunding().
   → If ≥ minimumFundingUsdc raised → state = OPERATING.
   → Else → state = FAILED_TO_FUND (governance can later vote to ABANDON).

7. WELL PRODUCES (off-chain, real-world):
   → Gross revenue: $X
   → Less 20% promoted interest to platform: 0.8X to LLC operating account
   → Less operating expenses: net USD remaining
   → Treasury bot executes OTC XOG buy with net USD
   → Treasury approves Deal contract for XOG
   → Treasury calls Deal.depositRoyaltyXog(xogAmount)
   → accXogPerUsd accumulator updates

8. INVESTOR: Calls Deal.claimRoyalty([tokenId]) anytime.
   → Pro-rata XOG transferred to investor wallet (now fungible).
   → Investor can hold, sell on DEX, or burn into a new Deal.

9. GOVERNANCE (later in well's life):
   → Any holder calls Deal.propose(WORKOVER/SALE/ABANDON, params).
   → Other holders call Deal.vote(proposalId, tokenId, support).
     - Vote weight = NFT's USD contribution.
   → After votingPeriod ends, anyone calls Deal.executeProposal(id).
     - Checks quorum + threshold (51% for WORKOVER, 67% for SALE/ABANDON).
     - On pass: executes the action.

10. END-OF-LIFE PATHS:
    A. WORKOVER passed → Deal.WORKOVER_FUNDING state. Existing holders
       can call Deal.workoverContribute() to burn additional XOG and grow
       their positions. Non-contributors are diluted.
    B. SALE passed → Treasury buys XOG with sale proceeds, deposits to
       Deal. Holders call claimSaleProceeds() → XOG paid pro-rata, NFTs
       burned, deal state = TERMINATED_SOLD.
    C. ABANDON passed → State = TERMINATED_ABANDONED. Holders call
       claimFinalRoyaltiesOnAbandonment() to sweep any unclaimed royalty
       XOG; their NFTs burn. No further payout.
```

## Why this architecture

**Burn-on-stake eliminates a whole class of gaming.** Investors can't
stake briefly to capture Year 1 deductions and then cycle out. There's no
"out" — only forward-looking value through royalties and end-of-life
events. Aligns investor and platform incentives perfectly.

**Soulbound positions enforce the legal structure.** Each PositionNFT
represents membership in a specific SPV/LLC. Non-transferability matches
the legal reality of working-interest ownership (transfer requires KYC,
re-papering, and operator consent). Force-transfer exists only via the
compliance role for estate and court-ordered transfers.

**USD-denominated economics throughout.** The XOG/USD oracle converts
XOG to USD at subscription time; all share calculations, distributions,
and votes use USD contribution. This is correct for working-interest tax
treatment (basis is dollars, not tokens) and for K-1 reporting.

**Per-deal governance is bounded.** No platform-wide DAO. PositionNFT
holders vote only on their specific deal's operational decisions
(continue, workover, sale, abandon). Founder retains all platform-level
authority per Executive Summary.

**Treasury bears the OTC complexity off-chain.** The Deal contract just
receives XOG deposits from treasury (after off-chain OTC buys) and
distributes via accumulator pattern. No on-chain DEX swaps, no slippage,
no MEV exposure on revenue distributions.

## Key parameters

| Parameter                          | Default                    | Set at              |
|-----------------------------------|----------------------------|---------------------|
| XOG hard cap                      | 1,000,000,000 (1B)         | XOG constructor     |
| Initial treasury mint             | 200,000,000 (200M)         | XOG constructor     |
| Per-epoch mint limit              | 50M / 30 days              | XOG (can tighten)   |
| Membership fee (USDC)             | Configurable               | MembershipRegistry  |
| Min subscription per investor     | $100,000 (per Exec Summary)| Per-deal at create  |
| Max subscription per investor     | $1M–$5M                    | Per-deal at create  |
| Funding window                    | 30–90 days                 | Per-deal at create  |
| Quorum for governance vote        | 25% (recommended)          | Per-deal at create  |
| Threshold WORKOVER                | 51%                        | Per-deal at create  |
| Threshold SALE/ABANDON            | 67%                        | Per-deal at create  |
| Voting period                     | 14 days (recommended)      | Per-deal at create  |
| Oracle max staleness              | 1 hour                     | Hardcoded in Deal   |

## Roles summary

| Role               | Held by                | Powers                                           |
|--------------------|------------------------|--------------------------------------------------|
| DEFAULT_ADMIN_ROLE | Multi-sig (founder)    | Grant/revoke all other roles, set treasury       |
| MINTER_ROLE (XOG)  | Treasury contract      | Mint XOG up to cap, subject to rate limit        |
| PAUSER_ROLE (XOG)  | Compliance multi-sig   | Pause all XOG transfers                          |
| COMPLIANCE_ROLE    | Compliance multi-sig   | Sanctions blocklist, force-transfer, revoke KYC  |
| GOVERNANCE_ROLE    | Multi-sig              | Tighten XOG mint limit                           |
| OPERATOR_ROLE      | Well operator          | Operational coordination (no on-chain power v1)  |
| TREASURY_ROLE      | Treasury contract      | Deposit royalty XOG into deals                   |
| FACTORY_ROLE       | DealFactory address    | (Reserved for future factory→Deal admin paths)   |
| DEAL_ROLE (NFT)    | Specific Deal contract | Mint/expand/burn positions on its NFT collection |
| VERIFIER_ROLE      | KYC oracle bot         | Push KYC status from Persona/Sumsub              |

## Files

```
contracts/
├── interfaces/
│   ├── IXogPriceOracle.sol     XOG/USD oracle interface
│   └── IDealDependencies.sol   Shared interfaces (IXOG, IPositionNFT, etc.)
└── contracts/
    ├── XOG.sol                 1B cap ERC-20 with burnForDeal, ERC-1404 lite
    ├── MembershipRegistry.sol  Paid soulbound credential
    ├── KYCRegistry.sol         Verifier-pushed identity registry
    ├── PositionNFT.sol         Soulbound deal positions
    ├── Deal.sol                Subscription + royalty + governance
    └── DealFactory.sol         Deal + PositionNFT deployment
```

## What's not in v5 yet

Saved for the next round (in priority order):

1. **XOE rebuild** — settlement instrument per the business plan:
   reserve-backed, no redemption, no yield, no governance, 0.5%
   transaction fee, used for B2B oil lifecycle settlements.
2. **XogAdminPriceOracle** — concrete implementation with the 10%
   per-update cap (carried over from v4, just needs verification).
3. **Updated frontend** — `SubscribePanel` replacing `StakePanel`,
   `MembershipPurchase` component, governance UI for proposals/voting.
4. **TaxCalculator update** — OBBBA permanent 100% bonus depreciation;
   permanent commitment messaging (no "what if I unstake" toggle since
   there's no unstake).
5. **New Deal wizard schema update** — $100k min default, USD-denominated
   funding goal, IDC/TDC allocation, voting parameters.
6. **Tests** — full coverage including governance flows.
7. **Deployment script** — Base Sepolia with treasury setup.

Then the business plan + whitepaper revisions to align with the final
architecture.

## Build verification

All six contracts compile clean against Solidity 0.8.24 with OpenZeppelin
5.x. No errors, only the standard "RecoverError" identifier warnings from
OZ's ECDSA library which are harmless.

```bash
cd contracts
solcjs --base-path . --include-path node_modules --bin contracts/*.sol
```
