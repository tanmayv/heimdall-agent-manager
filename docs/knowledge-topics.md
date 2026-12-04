# Knowledge topics

Open a project and select **Knowledge** to see its topics and the account's
global topics. A topic can start as just a question. Its current answer can
contain sections, each with individual claims and their sources. A source
reference carries a kind (`chat_message`, `task`, `decision`, or `commit`) and
an ID. A topic can be pinned and marked verified independently.

Global topics are visible across projects, unless limited to a role template.
Project topics are visible to the owning account's agents in that project,
again optionally restricted to a matching template. The `about-the-user` key
belongs in global scope. User accounts are isolated even when they choose the
same keys and roles.

## CLI and agent RPC

```sh
ham-ctl topic create --key about-the-user --scope global --title "What should agents know about me?"
ham-ctl topic create --key deployment --scope project --role tmpl_worker \
  --title "How do we deploy?"
ham-ctl topic list
ham-ctl topic show ktop_123
ham-ctl topic append ktop_123 --content-file rollout.md
ham-ctl topic edit ktop_123 --sections-file rollout.json --mark-verified
ham-ctl topic pin ktop_123
```

An agent with no current project must choose global scope. In operator mode,
pass `--project proj_…` for a project topic. `--content-file` creates one
answer section. Use `--sections-file` for a JSON array such as:

```json
[
  {
    "title": "Rollout",
    "claims": [
      {
        "text": "Promote the canary after the smoke tests pass.",
        "sources": [{"kind": "task", "id": "task_123"}]
      }
    ]
  }
]
```

For owner edits, save from the Knowledge page or use operator-mode CLI.
Agent `create` and `append` apply immediately. Agent `edit`, `pin` and
`edit --clear-sections` create a card without changing the current topic.
The owner can inspect the new answer in Attention and accept or reject it.
The card payload is owner-only, even for other agents on the same account.
A proposal cannot overwrite a newer revision. Reload the topic before making
a new proposal after a conflict.

The same operations are available through `agent.topic.list`, `agent.topic.show`,
`agent.topic.create`, `agent.topic.append`, `agent.topic.edit` and `agent.topic.pin`.
The list returns decrypted headers with a pagination cursor. Pass that value
as `after_id` for the next page. Show takes `topic_id` and returns the decrypted
header and sections. Both are scoped by verified instance identity. The
Bootstrap/K2 consumer can reuse the scoped sealed read and open helpers without
changing how topics are persisted.

## External MCP

Connections need explicit `mcp:topics:read` or `mcp:topics:write` consent.
The named capabilities are independent and do not grant card approval.
`topics.list` and `topics.get` return ciphertext. A vault-capable client opens
those values on its own device. `topics.create`, `topics.append`, `topics.edit`
and `topics.pin` accept complete vault v2 tokens from the calling device. The
Hub does not run hosted decryption or accept topic plaintext for sealing.

For create, list the exact project/template scope, check decrypted headers
for the requested key, and send the count of matching-scope topics as
`scope_count`. A concurrent insertion invalidates that count, so repeat the
read before retrying. For append, edit and pin, send the current
`expected_revision`. An append sends only new sections. Edit sends the
proposed current header and replacement section list, including an empty list
to remove all answer content. Pin sends only the updated header. Both edit
and pin return a pending card.

## Storage boundary

The Hub is responsible for scope, owner, revision and approval enforcement,
not for interpreting topic content. It stores one live row per topic. Only
owner/project/template IDs, the opaque topic ID and the revision are clear.
The key, title, pin, timestamps, sections and sources are vault sealed. A
section appended by an agent cannot replace the header or any existing
section. Its sealed update timestamp contributes to the effective topic
timestamp after decryption. Decided proposals do not retain their candidate
content in the card.

The design borrows the idea of a single owner-scoped living document and a
fresh-state write guard from Synap Core `synap/cloud/application/profile/store.py`
and `synap/cloud/application/profile/updater.py` at `9eb5159`. Heimdall does not
copy their inference or persistence code.
