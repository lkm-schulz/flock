---
name: engineering
description: Use when changing or reviewing Flock logic, provider integrations, persistence, or the app and service protocol.
---

# Engineering

- Trace the change from the caller to the component that owns the state. Identify the invariant that must hold before choosing a fix.
- Define inputs, outputs, errors, and cancellation behavior at the component boundary. Keep the implementation replaceable without edits to callers.
- Reuse an existing interface when the contract fits. Add an extension point only for a concrete use case.
- For protocol changes, check both Flock and flockd, version compatibility, and recovery with an older service. For stored data, test loading records from a previous version.
- For provider changes, replay a sanitized event sequence through the integration. Check ordering and identity across reconnects and compare reconstructed history with the live conversation.
- Start a bug fix with a reproducer. Verify the test fails for the expected reason and passes after the fix. Check behavior through the public interface and cover realistic edge cases.
- Review the final diff for unrelated edits, private data in fixtures, and failure paths that silently discard work.
