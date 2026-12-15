# 0042 — Check image signatures with Kyverno before a pod starts

- **Status:** Accepted
- **Date:** 2026-12-15
- **Deciders:** project owner
- **Consulted:** —
- **Informed:** future contributors

## Context and problem statement

Since Phase 7 the shared pipeline signs every image it publishes
([ADR-0032](0032-cicd-pipeline-reusable-workflow-oidc-cosign.md)).
Nothing in the cluster looks at that signature. A signature that nobody
checks protects nothing: anyone who can push to the image registry
could publish an image that skipped the tests and the scan, and the
cluster would run it.

ADR-0032 planned the check for Phase 8. Phase 8 switched it off in the
Kyverno install and deferred it to Phase 10. This record decides how it
is done.

Three facts were checked on 2026-12-15, before deciding:

- The three images the platform builds itself (`platform-hello`,
  `invoice-api`, the portal) all carry a valid signature.
- All three have the same signer:
  `https://github.com/kelechi-nwankpa/internal-developer-platform/.github/workflows/reusable-service-ci.yml@refs/heads/main`,
  issued by `https://token.actions.githubusercontent.com`.
  A service's pipeline calls the shared pipeline, and the signature
  names the shared pipeline, not the service's repository.
- Kyverno 1.15.1 is already installed and has six rules.

## Decision drivers

- Only an image that went through the shared pipeline may run.
- No work for developers, and none for each new service.
- A mistake in the rule must not stop healthy services.
- No new tool on a laptop cluster that is short of memory.

## Options considered

### Option A — Kyverno `verifyImages` rule

One more rule in the tool that already checks every pod.

- Pros: nothing new to install; same reports and same tests as the
  other six rules; one rule covers every service, present and future.
- Cons: Kyverno must reach the internet when a pod starts (the
  registry, and Sigstore's public services).

### Option B — Sigstore policy-controller

A separate admission controller made for this one job.

- Pros: built by the project that defines the signature format.
- Cons: a second controller to run, upgrade and monitor, doing a job
  the first can do. The node already ran out of memory once
  (2026-12-14).

### Option C — Keep signing, do not check

- Pros: no work, no risk of blocking a pod.
- Cons: the gap stays. The README lists it as a known limit.

## Decision

We chose **Option A**, with these four settings.

**1. The trusted signer is exact.** The subject must equal the shared
pipeline file on `refs/heads/main`, and the issuer must be GitHub's
token service. Not a pattern.

- Rejected: "any workflow in this repository" or "any branch". Anyone
  who can push a branch could edit the pipeline there to skip the scan,
  and the image would still be signed and accepted.
- Rejected: "any GitHub workflow". Every GitHub user could then sign an
  image this cluster accepts.

What the trust rests on: who can change `main` of the platform
repository. A rule set there requires pull requests and forbids force
pushes, and the repository administrator can bypass it. With one
owner that is acceptable. A team should remove the bypass and require
a review.

**2. Only the platform's own images are checked:**
`ghcr.io/kelechi-platform/*` and `ghcr.io/kelechi-nwankpa/*`.

- Rejected: all images. Third-party images (Grafana, ArgoCD, and so on)
  are not signed by this pipeline, and each project signs differently
  or not at all. That would be one rule per supplier.
- Consequence: this rule does not stop someone running a third-party
  image. Limiting which registries are allowed is a different rule and
  is not built.

**3. It starts in report-only mode (Audit).** A failed check is written
to a report and the pod still starts.

- Rejected: blocking (Enforce) from the first day. A mistake in the
  signer string would stop every platform image from restarting.

**4. Moving to blocking is a separate decision**, taken after the
reports have been read. It has a real cost on a laptop: the check needs
the internet when a pod starts, and this cluster loses its connection
after the Mac sleeps. In blocking mode a pod that restarts at that
moment cannot start.

**Outcome of setting 4 (2026-12-15):** the owner chose to stay on
report-only for the laptop cluster. Proven the same day in a throwaway
namespace: a signed image passed (the check took 5 seconds), an
unsigned image in the same registry was reported, and both pods
started. Because a report nobody reads protects nothing, the alert
`UnsignedPlatformImage` (emailed) fires on every failed check. Blocking
remains the intended setting for AWS and is not switched on there.

## Consequences

- **Positive:** an image that did not come from the shared pipeline on
  `main` is detected. New services are covered with no extra step,
  because they all share one signer.
- **Negative:** in report-only mode the pod still pulls by tag. Kyverno
  checks the signature of the content the tag points at when the pod is
  created, but it does not pin the pod to that content. Pinning (the
  tag rewritten to a digest) is only available in blocking mode.
- **Negative:** Kyverno now depends on the internet at pod start. In
  report-only mode a failure to reach it shows up as a failed report,
  not a blocked pod.
- **Negative:** moving the shared pipeline file, renaming the
  repository, or signing from a branch other than `main` breaks the
  check for every service at once. The rule and the pipeline must
  change together.
- **Neutral:** images built before signing was added would fail. None
  are running.

## When to revisit

- When deciding on blocking mode (the next step of this task).
- If the shared pipeline moves to its own repository: the signer string
  changes.
- If a team joins: remove the administrator bypass on `main`, and
  consider checking that the image was built from the service's own
  repository as well.
- If the cluster must work offline: Kyverno cannot check signatures
  without the network, so the rule would have to go or stay
  report-only.

## Related decisions

- [0032](0032-cicd-pipeline-reusable-workflow-oidc-cosign.md): the
  pipeline that signs.
- [0031](0031-golden-path-template-nodejs-fastify.md): the template
  whose services are covered.

## References

- [Kyverno: verify images with Sigstore cosign](https://kyverno.io/docs/policy-types/cluster-policy/verify-images/sigstore/)
- [Sigstore: keyless signing](https://docs.sigstore.dev/cosign/signing/overview/)
