# Demo script: from a form to a running service

A screen recording of about 3 minutes. It shows one thing: a developer fills in a form and gets a running service.

It runs on the laptop cluster and costs $0. It creates one real, public repository on GitHub.

**Record this last**, after the other Phase 10 tasks, so the video shows the finished platform.

## What the viewer should remember

1. One form replaces days of setup work.
2. Nobody logs in to the cluster. Every change goes through Git.
3. The service arrives with its tests, security scan, storage, HTTPS address and monitoring already in place.

## Before you record

Do these the same day, in this order. Each one has caused a failed run before.

| # | Check | How | Good result |
|---|---|---|---|
| 1 | The node has memory to spare | `docker exec idp-control-plane free -m` | Swap "used" well under 900 |
| 2 | Vault is unsealed | `kubectl -n vault exec vault-0 -- vault status` | `Sealed false` |
| 3 | Every application is healthy | `kubectl -n argocd get applications` | All `Synced` and `Healthy` |
| 4 | The service name is free | Open `github.com/kelechi-platform` | No repository called `orders-api` |
| 5 | You are signed in everywhere | Open each tab listed below | No login pages |

If check 1 fails, restart the node and unseal Vault first (`docs/runbooks/kind-recovery.md`, Failure Mode 1). A recording made on a struggling cluster will show slow pages and red tiles.

### Tabs to open, in this order

| Tab | Address | Needs |
|---|---|---|
| 1. Portal | `http://localhost:7007` | Port-forward to Backstage on 7007 |
| 2. GitHub organisation | `https://github.com/kelechi-platform` | |
| 3. Platform pull requests | `https://github.com/kelechi-nwankpa/internal-developer-platform/pulls` | |
| 4. ArgoCD | `https://localhost:8081` | Port-forward to ArgoCD on 8081 (not 8080, which stalls on this Mac) |
| 5. Grafana, Explore page | `http://localhost:3000/explore` | Port-forward to Grafana on 3000 |

Also open one terminal with a large font and paste this, without pressing Enter:

```bash
curl -sk --resolve orders-api.idp.seniormankelz.dev:443:127.0.0.1 \
  https://orders-api.idp.seniormankelz.dev/hello | jq
```

### Recording settings

- Record one browser window and the terminal, not the whole desktop.
- Hide the bookmarks bar and close other tabs. Other tabs show personal information.
- Zoom the browser to 125% so text is readable on a phone.
- Record the whole run in one take. Cut the waiting afterwards; do not stop the recording.

## The script

"Say" is a guide. Use your own words, and keep each line short.

### Scene 1: the problem (15 seconds)

**Show:** the portal's home page, then the Catalog page.

**Say:** "Setting up a new service usually takes days: a repository, a pipeline, security checks, storage, a web address, monitoring. This platform does it from one form. This is the portal, and these are the parts of the platform it knows about."

### Scene 2: the form (30 seconds)

**Do:** click **Create**, choose **Node.js + Fastify service (golden path)**, and fill in:

| Field | Value |
|---|---|
| Service name | `orders-api` |
| Owner team | `platform-team` |
| Short description | `Orders service created in the demo` |
| Image tag | leave as it is |
| Repository | owner `kelechi-platform`, name `orders-api` |

**Say:** "I give it a name, an owner and a description. That is all a developer has to decide."

**Do:** press **Create**.

### Scene 3: what the form made (20 seconds)

**Show:** the five green ticks, then click **Service repository**.

**Say:** "In about twenty seconds it created a repository with working code, tests, a Dockerfile and a pipeline. It also opened a pull request asking the platform to run this service. Nothing is running yet."

### Scene 4: the pipeline (30 seconds on screen, about 4 minutes real time)

**Show:** the repository's **Actions** tab, then click the running workflow so the stages are visible.

**Say:** "The pipeline started by itself. It runs the tests, builds the image, and scans it for known security problems. If the scan finds a serious one, it stops here and nothing is published. Then it publishes the image, signs it, and writes the exact version into Git."

**Cut** the waiting when you edit. Keep the moment each stage turns green.

### Scene 5: the one manual gap (10 seconds)

**Do:** open the organisation's **Packages**, click `orders-api`, then **Package settings → Change visibility → Public**.

**Say:** "One step is still done by hand. GitHub keeps a new image private, so I make it public. This is a known limit and it is listed in the README."

Saying this out loud is a strength. It shows you know where the platform stops.

### Scene 6: the approval (15 seconds)

**Show:** tab 3, the pull request "deploy orders-api via ArgoCD". Open **Files changed** to show it is one small file.

**Say:** "This is the only approval. One file that tells the platform about the new service. Merging it is the decision to deploy, and Git keeps the record of who decided."

**Do:** press **Squash and merge**, then confirm.

### Scene 7: the platform takes over (20 seconds)

**Show:** tab 4, ArgoCD. Wait for the `orders-api` tile to appear and turn green. Click it to show the tree of parts.

**Say:** "I did not run a single command against the cluster. The platform read Git, created a separate area for the service, started two copies, created its storage bucket and connected its address."

### Scene 8: the proof (15 seconds)

**Do:** switch to the terminal and press Enter on the prepared command.

**Say:** "And here it is answering. It wrote a file into its own bucket and read it back, over HTTPS."

### Scene 9: monitoring was already there (20 seconds)

**Show:** tab 5, Grafana Explore. Choose **Loki** and run `{app="orders-api"}`. Click a log line, then its trace link.

**Say:** "Its logs, metrics and traces were collected from the first request. Nobody set that up for this service. It came with the template."

### Closing (10 seconds)

**Show:** the portal again, with `orders-api` in the catalogue.

**Say:** "From an empty form to a running, scanned, monitored service in about five minutes of machine time. All the code and the decisions behind it are in the repository linked below."

## If something goes wrong while recording

| What you see | Likely cause | What to do |
|---|---|---|
| The form fails at "Create GitHub repo" | The name is taken, or the owner is not `kelechi-platform` | Start over with another name |
| The scan stage fails | A new security finding was published since the last run | Stop. This is the scan working. Fix the template first, record another day |
| Pods show "ImagePullBackOff" in ArgoCD | Scene 5 was skipped, or the pull request was merged before the pipeline finished | Make the image public, then wait a minute |
| The ArgoCD tile takes minutes to appear | ArgoCD checks Git on a timer of up to 3 minutes | Wait. Cut the gap when editing |
| The `curl` command prints nothing | The pods are still starting | Wait 20 seconds and run it again |
| Pages load slowly, tiles turn yellow | The node is short of memory | Stop and do check 1 again |

## After recording

1. Decide whether to keep `orders-api`. To remove it: revert the merged pull request in the platform repository, wait for ArgoCD to delete the service, then delete the repository and the image on GitHub.
2. Take four still screenshots from the recording for the README: the form, the pipeline stages, the ArgoCD tree, the terminal answer.
3. Upload the video and add its link to the README.

## Real numbers you can quote

Measured on 15 December 2026 with the service `invoice-api`. Details are in `docs/phases/phase-10-showcase.md`.

| Stage | Time |
|---|---|
| Form to repository and pull request | 22 seconds |
| First pipeline run | 3 minutes 54 seconds |
| Merge to first answered request | 50 seconds |
| A later change, merge to running | 4 minutes |
