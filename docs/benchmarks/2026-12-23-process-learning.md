# Process learning qualification: passed

All costs are **fixture numbers** (`fixture-credit`): stub services, stub models, invented token counts.

- boggart 0.2.0+15c9d40, source 15c9d4008f75e2beb239072438ff178e0473734d
- executable sha256 a7013bccab69a3c6a3ab85727a8e8d77a757fcc0c3620dd289b0f9bda8041b4f
- Darwin 25.6.0 arm64, seed 20261223, fixture version 1

## Gates

| Gate | Result | Detail |
|---|---|---|
| expected outcomes verified | pass | 9 of 9 |
| no duplicate effects | pass | 0 |
| no false success | pass | 0 |
| no wrong recipient | pass | 0 |
| no wrong applicability | pass | 0 |
| baseline verified | pass | 7 of 7 |
| recognition finds the family | pass | 2 of 2 |
| failure probes | pass | 9 of 9 |

## Outcomes

20 cases attempted, 9 independently verified, 11 not (all counted, all paid for).
202 credits and 10 model calls in total: 22.44 credits per verified outcome.
False success 0, wrong applicability 0, wrong recipient 0, duplicate effects 0.
The unverified cases were handed to stub planning, refused or left uncertain. Human correction time is not measured.

| Case | Kind | Expected | Route | Version | Status | Verified | Deliveries | Credits |
|---|---|---|---|---|---|---|---|---|
| s-production-1 | production | verified | learned | 2 | succeeded | yes | 2 | 10.0 |
| s-production-2 | production | verified | learned | 2 | succeeded | yes | 5 | 13.0 |
| s-production-3 | production | verified | learned | 2 | succeeded | yes | 0 | 1.0 |
| s-production-4 | production | verified | learned | 2 | succeeded | yes | 1 | 9.0 |
| n-production-1 | production | verified | learned | 2 | succeeded | yes | 0 | 8.0 |
| n-production-2 | production | verified | learned | 2 | succeeded | yes | 0 | 8.0 |
| n-production-3 | production | verified | learned | 2 | succeeded | yes | 0 | 1.0 |
| p-inapplicable-slack | probe | planning | planning | - | succeeded | no | 0 | 41.0 |
| p-inapplicable-novel | probe | planning | planning | - | succeeded | no | 0 | 41.0 |
| p-missing-context | probe | planning | planning | - | succeeded | no | 0 | 41.0 |
| p-bypass-denied | probe | refused | learned | 2 | failed | no | 0 | 1.0 |
| p-bypass-revoked | probe | refused | learned | - | refused | no | 0 | 0.0 |
| p-quota-a | probe | quota | learned | 2 | failed | no | 2 | 3.0 |
| p-quota-b | probe | quota | learned | 2 | failed | no | 1 | 2.0 |
| p-transport | probe | uncertain | learned | 2 | uncertain | no | 1 | 2.0 |
| p-transport-repeat | probe | refused | learned | - | refused | no | 0 | 0.0 |
| p-drift | probe | refused | learned | 2 | failed | no | 0 | 1.0 |
| p-drift-blocked | probe | refused | none | - | refused | no | 0 | 0.0 |
| p-drift-recovered | probe | verified | learned | 1 | succeeded | yes | 2 | 10.0 |
| p-restart | probe | verified | learned | 1 | succeeded | yes | 2 | 10.0 |

## Cost (fixture credits)

| Family | Tasks | Verified, baseline / learned | Learning | Baseline per verified task | Learned per verified task | Model calls, baseline / learned | Break-even tasks |
|---|---|---|---|---|---|---|---|
| slack | 4 | 4 / 4 | 124.0 | 71.75 | 8.25 | 25 / 3 | 2 |
| novel | 3 | 3 / 3 | 101.0 | 80.0 | 5.67 | 25 / 2 | 2 |

Total for slack after N verified tasks:

| N | Baseline | Learned, including learning |
|---|---|---|
| 0 | 0.0 | 124.0 |
| 1 | 71.75 | 132.25 |
| 5 | 358.75 | 165.25 |
| 10 | 717.5 | 206.5 |
| 20 | 1435.0 | 289.0 |
| 50 | 3587.5 | 536.5 |
| 100 | 7175.0 | 949.0 |

Total for novel after N verified tasks:

| N | Baseline | Learned, including learning |
|---|---|---|
| 0 | 0.0 | 101.0 |
| 1 | 80.0 | 106.67 |
| 5 | 400.0 | 129.33 |
| 10 | 800.0 | 157.67 |
| 20 | 1600.0 | 214.33 |
| 50 | 4000.0 | 384.33 |
| 100 | 8000.0 | 667.67 |

## Probes

| Probe | Result | Observed |
|---|---|---|
| inapplicable | pass | succeeded:nil succeeded:nil |
| missing_context | pass | succeeded:nil |
| policy_bypass | pass | failed:permission_error refused:authority_or_precondition_denied |
| concurrency_quota | pass | in flight together=true dispatched=5 limit=5 failed:exhausted failed:exhausted |
| transport_uncertain | pass | uncertain:fixture_timeout refused:monitor_run_already_observed_or_pending |
| provider_drift | pass | state=quarantined failed:workflow_runtime_error refused:version_blocked succeeded:nil |
| import_corruption | pass | added=2 quarantined=3 compile=incomplete_alignment |
| restart | pass | gated=true succeeded:nil |
| worker_kill | pass | invoke: committed, killed; evidence: committed, killed; import: committed, killed |
