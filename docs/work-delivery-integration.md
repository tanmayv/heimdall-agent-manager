# Linking integration work

A new integration event reaches the chain coordinator as a
`[taskv2] integration_needed` notice. It includes the cause, work head,
destination tip, and a suggested brief. Identical event keys do not notify
again, even if reported by another clone.

Create the integrate ticket with the normal task workflow, then run
`ham-ctl task integration link <original-task-id> <integrate-task-id>`.
The API equivalent is `PUT /api/v1/tasks/{original-task-id}/delivery/integration`
with `{"integrate_task_id":"..."}`. Only the chain owner or coordinator
may link two existing tickets in the same active chain. Repeating the same
link is idempotent. It does not replace an existing different link.

The task-delivery read exposes the live related task ID, title, and state as
`integrate_task` on the original and `original_task` on the integrate ticket.
Missing links are `null`. Linking does not mark the original landed.
