# Sequence Diagram of Agent Lock Locking

```mermaid
---
config:
  layout: elk
  look: handDrawn
  fontFamily: Open Sans Variable, sans-serif
  theme: redux-color
---
sequenceDiagram
  participant O as Orchestrator (alock)
  participant A as Sub-agent billing-a
  participant B as Sub-agent billing-b
  participant S as Lock store (Redis or .git/agent-locks)
  Note over O,S: Store.for reads the backend marker, claiming it on a virgin tree
  Note over O,S: each claim's conflict check and write run inside one store-wide mutex
  O->>S: acquire src/**
  S-->>O: ACQUIRED
  par fan out, billing-a claims first
    A->>S: AGENT_ID=billing-a acquire src/billing/**
    S-->>A: ACQUIRED, parent inferred as the orchestrator
  and
    B->>S: AGENT_ID=billing-b acquire src/billing/tax.rb
    S-->>B: REFUSED, held by billing-a
  end
  B->>S: AGENT_ID=billing-b acquire src/shipping/**
  S-->>B: ACQUIRED
  A->>S: AGENT_ID=billing-a release-all
  Note over O,S: the orchestrator's src/** survives its children's release-all
  Note over O,S: clones and machines that use one Redis share these locks, per repository and branch
```
