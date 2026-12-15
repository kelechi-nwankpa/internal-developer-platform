# Phase 10: Polish for showcase

**Status:** in progress.

The aim of this phase is that a stranger can read the project and believe it. That means the documents match the files, and the main claim has been tested for real.

## The real Create run (15 December 2026)

Until this day the path "form to running service" had been tested in pieces, at different times. One service, `platform-hello`, had been through it, in Phase 5 to 7, and was then fixed by hand several times. Nobody had created a second service since.

On 15 December a new service, [`invoice-api`](https://github.com/kelechi-platform/invoice-api), was created through the form on the laptop cluster. It took six fixes before it ran.

### Measured times

| Stage | Time |
|---|---|
| Form submitted to repository, pull request and catalogue entry | 22 seconds |
| First pipeline run on `main` (test, build for two processor types, scan, publish, sign, commit the image tag) | 3 min 54 s |
| Platform pull request merged to first answered request | 50 seconds |
| A later change merged to both new copies running | 4 minutes |

### What went wrong, in the order it was found

| # | What happened | Cause | Fix |
|---|---|---|---|
| 1 | The form failed at "create repository" with "Rate Limit Exceeded" | The form allowed a personal account as owner. A GitHub App cannot create a repository there. This was already known from Phase 5, and the form still allowed it | The form now offers only the organisation |
| 2 | The first pipeline run failed at the security scan before scanning anything | The shared pipeline required a `.trivyignore` file in every repository. The template did not create one | The pipeline uses an empty list when the file is missing. The template ships an empty file with the rules for exceptions |
| 3 | The scan then found 11 HIGH or CRITICAL findings | 8 in the Debian 12 base image, 3 in the library `cross-spawn` | Base image moved to the Debian 13 version, which scanned clean. Library upgraded. No exceptions added |
| 4 | The fix could not be merged, and the pipeline's deploy commit would have been rejected | The form's "create repository" step protects `main` by default: one approval, pull requests only. The organisation has one member | The template switches that protection off. A team would keep it and let only the pipeline bypass it; that is not built |
| 5 | The cluster could not have downloaded the image | GitHub makes a new image private by default in an organisation, and the organisation blocked public images | Done by hand: allow public images in the organisation, then switch the image to public. **Still a manual step for every new service** |
| 6 | ArgoCD showed the healthy service as Degraded | The template added a helper that copies settings from Vault. A new service has no settings, so the helper reported an error | The helper is off by default. A service turns it on with one line when it has a secret |

### What this shows

- **A green form is not a deployed service.** The form reported success at 22 seconds. Faults 2 to 6 all came after that, in places the developer who filled in the form would not have been looking.
- **The one working service hid the faults.** `platform-hello` passed because of things done to it by hand: an ignore file, a public image, no branch protection. None of those were in the template.
- **A fix to the template does not reach services that already exist.** Faults 3 and 6 had to be fixed twice: once in the template and once in `invoice-api`. A fix to the shared pipeline (fault 2) reached every service at once.

### Not yet proven

- The corrected template has not been run from the form a second time. Each fix was tested on `invoice-api`, but a fresh run is the only proof that a new service now needs just the two expected manual steps.
- `platform-hello` still ignores the seven base-image findings that `invoice-api` removed. It should move to the Debian 13 base image and have its ignore list emptied.
