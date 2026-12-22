# Evidence for a quality review

Map supported platforms, main user journeys and CI commands from the repository before
choosing checks. Test an ordinary path, a boundary and a recovery path for each critical
flow. Write down the exact build, environment, inputs, expected result, observation and
reproduction rate. Prefer realistic user workflows over assertions on implementation text.

| Area | Useful evidence |
| --- | --- |
| Visual UI | Inspect rendered desktop and narrow layouts, long localized content, zoom, loading, empty and error states. Check clipping, contrast and readable focus. Keep before/after views for visible changes. |
| Interaction | Exercise keyboard and pointer paths, focus return, navigation, cancellation, duplicate submission and recovery. For a CLI, verify prompts, help, non-interactive behavior, stderr, stdout and exit status. |
| Functionality | Follow state across service, storage and restart. Verify invalid inputs, concurrency, retries and partial responses with disposable data. Check that success means the expected effect actually occurred. |
| Performance | Reproduce under the same workload and build. Compare repeated timings, request counts or peak resource use. Separate cold starts and noise. Avoid broad optimization without a measurable cost. |
| Maintainability | Find divergent implementations, unreachable paths, misleading contracts and tests that pass while behavior fails. Tie changes to concrete defects or maintenance cost and cover the external behavior. |

For libraries and tools, use real consumers, processes, temporary Git repositories or
local HTTP fixtures as appropriate. Mark inapplicable UI checks explicitly. Identify
what mocks cannot establish about live services. Where the project lacks E2E coverage,
exercise a small real workflow against a disposable target and document its limits.

For each failure, rerun the narrow case, compare to the unmodified base and distinguish
a product defect from a flaky fixture or infrastructure failure. Preserve the first
failure and the retest. Never silence assertions or reinterpret a partial suite as green.
On subsequent rounds inspect the cumulative diff, interactions between fixes and new
upstream commits. Stop when the latest round meets the gates in the skill.
