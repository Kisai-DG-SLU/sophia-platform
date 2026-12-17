# SOPHIA Architecture

SOPHIA (Sovereign Orchestrator Platform for Holistic Intelligence Architecture) is an experimental open architecture designed to orchestrate artificial intelligence systems in a sovereign and secure environment.

The platform assembles open-source components into a coherent infrastructure that enables organizations to deploy, govern and operate AI systems while preserving control over their data and infrastructure.

---

# Architectural Principles

- **Sovereignty** over data, models and infrastructure; target: fully local inference (see [Inference and Hardware](concepts/11-inference-materiel.en.md)).
- **Model-agnostic**: the architecture depends on no specific model. Each agent, being a pod, can use a different model, from the smallest local model to the largest. The system's intelligence resides in the architecture, not the model.
- **Code orchestrates, the model thinks, rules decide**: analysis by the model, decision by rules, execution by a deterministic skill (see [Deterministic Automation](concepts/09-automation-deterministe.en.md)).
- Strict network isolation between critical components.
- Modular integration of open-source technologies.
- Reproducible infrastructure deployment.
- Auditability of AI interactions.

The architecture is designed to be **model-agnostic**, **software-agnostic**, and **hardware-agnostic**. Each component can be replaced by an equivalent alternative, open-source, proprietary, or internally developed. The choices of the reference implementation are examples among many possible configurations.

---

# High-Level Architecture

SOPHIA is built on a Kubernetes platform (OKD / OpenShift). Core services are isolated in dedicated namespaces, development and application environments in separate zones.

```
            users (VPN, SSO)
                     |
          +----------------------+
          |  interface (apps)    |   top layer: identity, guards,
          |  requester           |   short answers, approvals
          +----------+-----------+
                     | requests
          +----------v-----------+        +-------------------+
          |  sophia-core         |------->| sophia-inference  |
          |  model router        |        | local models      |
          |  dispatcher          |        +-------------------+
          |  workflows, bus      |        +-------------------+
          +----------+-----------+------->| sophia-memory     |
                     | missions           | memory (RAG)      |
          +----------v-----------+        +-------------------+
          |  pantheon agents     |        +-------------------+
          |  executors           |------->| sophia-skills     |
          +----------------------+        | MCP tools         |
                                          +-------------------+
          sophia-git: code, specs      sophia-dmz: web, sanitized
```

---

# Two Layers

- **Top layer: the interface.** It carries user identity, guards, short answers and human approvals. For a simple request, it understands the request in constrained output, and the server builds the tool call (in service). For what it cannot do alone, it becomes a **requester** of the dispatcher (planned). It is also the **dashboard**: the shell that displays each application in the centre, under its own sign-in, and gathers their deterministic summaries; the whole page remains the chat's, applications are only frames from a closed list (in progress, see [chat interface](../deploy/okd/apps/chat-interface/README.en.md)).
- **Bottom layer: the agents.** They are **executors**, reached by the dispatcher only. They never talk to each other.
- **Shared services**: the language model and memory are called by both layers, each with its own rights.

---

# Agent Orchestration

| Component | Role | Status |
|---|---|---|
| **Dispatcher** (`sophia-core`) | single entry point for requests; identity proven by service account token; deterministic rules (who asks what of whom, approvals, quotas); one durable workflow per request; destination filters; two-level human approvals | in service |
| **Temporal** (`sophia-core`) | durable workflows; **single application client: the dispatcher**; each workflow's history serves as its log | in service |
| **RabbitMQ** (`sophia-core`) | **events**: each step of a delegation is published on an events exchange by the dispatcher, the only publisher; dead-letter queues | in service, without agent accounts; consumers planned |
| **Autonomous agents** (Hermes Agent, pinned version) | where a free loop with tools is the job: development, then maintenance and deployment with a closed tool list and every command approved | development in acceptance testing, the rest planned |
| **Planner** | open goals: a workflow in code that asks the model for one decision at a time, has it validated by rules and executed by the dispatcher | planned, prototype to be compared with a planner agent |
| **Supervision** | deterministic read functions exposed to the dispatcher, in a separate pod; interpretation is left to the model inside an "incident" workflow | planned: designed and tested |
| **Metrics and alerts** | monitoring of the platform's workloads, alert rules, node exporter | in service |

Details: [Agent Pantheon](concepts/08-pantheon-agentique.en.md), [Observability](concepts/10-observabilite.en.md).

---

# Core Namespaces

## sophia-core

Central orchestration layer: model routing (LiteLLM), delegation dispatcher, durable workflows (Temporal), event bus (RabbitMQ), shared relational database (PostgreSQL 18, one role per database, dedicated volume).

## sophia-inference

Local model execution: hosting, CPU and GPU inference, isolation without network access.

Technologies (example): llama.cpp (text and vision, GPU), stable-diffusion.cpp (images, CPU), voice models on CPU. Alternatives: vLLM, Ollama.

## sophia-memory

Persistent knowledge: vector storage, RAG indexing, embedding. Memory is a **service**, called by the interface as well as by the agents, each according to its rights.

Technologies (example): Qdrant.

## sophia-git

Knowledge and code governance: project memory, specifications, versioning.

Technologies (example): Forgejo.

## sophia-skills

Local tools: MCP servers, context injection, tools for the interface and the agents.

## sophia-storage

Shared S3 object storage: one identity and one bucket per application, default deny on ingress and egress.

Technologies (example): SeaweedFS.

## sophia-dmz

Secure web acquisition: extraction, sanitization, anti-tracking mechanisms.

---

# Data Shared Between Applications

When several applications need the same data (customers, invoices, payments received), they read it from **one shared database per business domain**, on the shared PostgreSQL instance, **with no API and no copy** between them:

- **each writer owns its schema** and alone defines its structure, in its own repository; there is no shared repository and no central migration;
- what another application reads goes through **versioned views and functions** (`<object>_v1`), which are **the contract**; an incompatible change gives a `_v2` alongside, and the `_v1` is only removed once all its readers have moved;
- the contract holds in three layers: **PostgreSQL** refuses to drop or retype a column a view depends on; **the writer** tests each shared object against its contract file and its examples; **the reader** checks the contract at startup and on each read failure, and only makes the affected function unavailable, never refusing to start;
- every piece of data read from another application goes through a deterministic check; a non-compliant row is set aside and counted, never corrected;
- an application keeps its own data in its own database.

In service for the business applications (customers, invoicing, finances) and for the household: the shared household database holds the places, written by the dashboard and read by the modules (the Cooking module reads the residence there), and the Cooking module's data, which publishes its views there. Planned on the same model: the household members. Recipe: [PostgreSQL 18](../deploy/okd/core/postgres18/README.en.md#shared-database-of-a-domain).

## Receiving Electronic Invoices

The French e-invoicing reform requires every company to receive its supplier invoices through an accredited platform of its choice. A separate module collects them (in service, on trial: real reception starts when switching to production):

- **a dedicated namespace**, with no ingress at all; egress to the shared PostgreSQL database and to the platform's API only, named in the namespace's egress rule, everything else refused; no Kubernetes API token, no privilege, read-only filesystem;
- **inactive**, with no network call nor database connection, as long as it does not run in that namespace, its credentials are missing or the platform's address is not encrypted;
- every 5 minutes, it resumes after the last invoice received, downloads each original (PDF or XML) and records it with **the SHA-256 checksum of the bytes received**, one invoice per transaction: a failure stops the run without skipping an invoice, and the uniqueness of the platform's identifier forbids any duplicate;
- the table is **append-only**: deletion, truncation and modification are refused by the database itself; only the purge of the file, later and only once, will be allowed, and it keeps the checksum;
- **guard on the token's company**: before each run, the company the platform token belongs to is compared with the company of the invoices already received; if it has changed while invoices of the former one remain, reception stops, rather than mixing two numbering sequences and skipping invoices;
- received invoices live in the **business activity's shared database**, in the module's schema, and the business applications read them through a versioned view (`receptions_v1`) granted to a read role, following the rules above; the module's role has only the connection and its schema, with no administration power.

---

# Development and Runtime Zones

| Namespace | Role |
|---|---|
| agents namespace | pantheon pods, one service account and one UID per pod |
| sophia-sandbox | development environments, without privilege on the node; planned: one ephemeral virtual cluster per project |
| sophia-test | CI/CD validation |
| sophia-apps | modules |
| sophia-interface | the chat interface, now the dashboard, out of the deployment agent's reach; its egress towards applications is explicit |
| sophia-workflow | the visualisation tool, same reason |
| sophia-workspace | the office suite: files and online editing |
| sophia-fichiers-pro | business documents, restricted to the entreprise group: a second instance of the office suite (files and online editing) behind its own authentication proxy, with no Internet egress; Sophia reads them under the person's identity, read-only |
| sophia-messagerie | the household's permanent chat: XMPP (Converse.js and Prosody), in service, in acceptance testing, displayed in the dashboard, with "tell"; Matrix readable until the end of acceptance testing, then dismantled |
| sophia-visio | video conferencing (Jitsi Meet) through the browser only, in service, in acceptance testing; displayed in the dashboard |
| sophia-postes | one browser workstation per child, switched on on demand and off when idle by a gatekeeper; displayed in the dashboard |
| build namespaces | building sensitive tools, with no agent account |
| prod-* | tenant workloads |

---

# Infrastructure Platform

The reference implementation runs on a single-node Kubernetes cluster (OKD) deployed on a bare-metal server.

- Kubernetes orchestration;
- strict network policies;
- local persistent storage;
- hardware-agnostic design: any infrastructure meeting the requirements can be substituted.

The Proof of Concept hardware is documented in the deployment section; sharing the graphics card and the CPU budget in [Inference and Hardware](concepts/11-inference-materiel.en.md). These choices are not prescriptive: each organization adapts the infrastructure to its context, scale and security requirements.

---

# Anti-Hallucination Architecture

The platform constrains hallucinations through architecture, not model capability. These mechanisms work independently of the underlying model:

- **RBAC confinement**: each agent has strictly minimal permissions. If an agent hallucinates a destructive command outside its scope, the cluster rejects it.
- **Decision without a model**: the dispatcher accepts or refuses each request according to versioned rules that no model can change.
- **Code-enforced human approval**: approval of the plan, then of each command, through a single authenticated path; a signal carries only a decision and a hash.
- **Constrained output**: the model answers in an imposed schema; any deviation is rejected by the rules.
- **Network isolation**: NetworkPolicies open the agents' entry to the dispatcher only.
- **Supervision**: read-only access to the whole system makes it possible to alert on abnormal behavior.

These mechanisms work with any model, from the smallest (a few billion parameters) to the largest. The architecture assumes no agentic capability from the model: behavior is enforced by pod structure, RBAC, rules and infrastructure.

---

# Status

The architecture is experimental. Infrastructure, model routing, local inference (agents included), identity, the dispatcher and its workflows, metrics and alerts (filtered, sent to the administrator outside the platform), CPU priorities, object storage and the dashboard shell are in service; the status of each function is detailed in the [functional scope](functional-scope.en.md) and the [roadmap](roadmap.en.md).
