# FormField

Form rows use system `Form` (inset grouped) for server editing, library renaming, and metadata editing.

## Rules
- Labels are 92pt wide and left-aligned, with input on the right. Placeholders give examples rather than repeat labels (“e.g. Comics”).
- Show protocol-specific fields: SMB = Address, Port, Share, Start Folder; WebDAV = Address, Port, Server Path, Start Folder.
- Errors: field labels use `danger`, explanations appear in section footnotes, and entered content is retained. The explanation clears once the marked fields are fixed.
- The sign-in picker has its own full-width row at standard text sizes; use a menu when the segment titles do not fit. Accessibility sizes retain a labeled menu row.
- Test Connection has a separate section after Sign In. It checks the current draft without saving, dismisses the keyboard, disables itself while running, and shows progress, success with the listed item count, or a danger-styled error title and message in the footer. The idle footer explains the check; the testing footer is empty. Invalid drafts use the same field marks and section errors as Save without connecting.
- Draft edits and sheet dismissal cancel the test and reset its status. Announce completed results to VoiceOver. Saving still only validates and persists configuration. See [implementation limits](../../05-batches.md#remote-and-storage) for form differences.
- Before saving address or account changes, use ConfirmDialog to explain history, shortcuts, and local copies that may be cleared.
- Leaving with unsaved changes: system confirmation with Discard Changes / Keep Editing; swiping down must not silently discard them.
