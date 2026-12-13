# Sonar as a remote service (roadmap)

::: warning Roadmap, not scheduled
Nothing on this page is built. It is the design of a possible later step, kept so the decision can be made with the facts in hand. Today Sonar listens on `localhost` only, and that does not change until the owner decides otherwise (see [Decision](#decision)).
:::

## The need

Watch a deployment from a phone while travelling, from home, in a customer meeting, or hand someone a read-only link, without opening Sonar's own port to the network and without giving anyone a path to the lab. Today the two ways are a remote desktop session to the workstation, or a [status page](./run.md#a-status-page-for-a-phone) made from a recording (a snapshot, not live).

## Design

Three parts, all outbound-only from the lab.

| Part | Where | What it does |
| --- | --- | --- |
| **Runner** | On the workstation or jump server that runs Sonar today | Runs Sonar as now (read-only towards Azure and the nodes). A small shipper reads Sonar's own local API (the state, the log lines, the tailer status; the same data a recording holds, masked the same way) and pushes it out over HTTPS. It never accepts an inbound connection. |
| **Relay** | A hosted service (for example an Azure Container App or Function with a small store) | Receives the pushes from one or more runners, keeps the latest state and a bounded log buffer per deployment, and serves the Sonar page and a read-only API to signed-in viewers. It holds no credential for Azure or for the nodes and cannot reach the lab. |
| **Viewer** | A browser on any device | Opens the relay's address, signs in, and sees the same page Sonar shows locally, fed from the relay instead of the local server. |

A **read-only share** is a link to one deployment with a viewer role and an expiry. Creating or revoking it happens on the relay, by someone with the owner role. The link carries no write path: the relay has only GET routes towards viewers, like Sonar.

```
lab:  Azure / nodes --read--> Sonar --local API--> shipper --HTTPS out--> relay <--HTTPS-- viewer (phone)
```

## Security model

- **Sign-in.** Viewers sign in with Microsoft Entra ID (the organisation's tenant); an external guest or a customer is a guest account or a share link with an expiry, never a shared password. The runner authenticates to the relay with its own identity (a managed identity or a certificate-based service principal), not with a person's sign-in.
- **Read-only.** The relay exposes GET only to viewers, as Sonar's own API does. The runner-to-relay channel is push only and carries no command back: there is no way to start, retry, cancel or change anything from the relay or a share.
- **Masking.** Everything leaves the lab already masked by Sonar's secret masking (passwords, tokens, keys, the log credential). For a customer meeting or a public link the runner ships the **publishable** form (every identifier replaced by a stable pseudonym, checked before it is sent: [Publishable recordings](./reference/publishable-recordings.md)). The relay refuses a payload that fails that check when the deployment is marked *shareable*.
- **Least data.** No log text is stored longer than the bounded buffer; the relay keeps no recordings unless the owner turns that on; the store is encrypted at rest and removable per deployment.
- **No inbound path.** The lab opens no port. If the relay is compromised it holds masked, read-only data and no credential that reaches the lab.
- **Audit.** The relay logs who opened which deployment and when, and every share created or revoked.

## Effort and risks

A first version is a shipper (reuse of the recording writer), a relay with Entra sign-in, a store and the page served from the relay: a project of its own with a hosting cost, an owner for the service and an operating burden (patching, access reviews). The main risk is data leaving the lab: it is acceptable only with the masking and publishable rules above and an explicit owner decision per deployment.

## Decision

**Needs the owner.** Recommendation: do not build it now. The status page made from a recording covers the phone and the customer-meeting cases that need no live view, and a remote desktop session covers the rest, with no new service to run or secure. Build the relay when a live view for people outside the lab is a real requirement. Until the owner records the decision here, this item stays on the roadmap.
