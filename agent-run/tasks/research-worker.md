---
description: Demo research worker for the worker -> reviewer chain (APB-84). Web only, no files.
toolsets: [web]
model: mistral-small-2603
timeout_minutes: 10
---
Research this question on the web and answer it:

What are five notable changes in Debian 13 "trixie" compared with Debian 12 "bookworm"?

Rules:
- Give exactly five changes as a Markdown numbered list, one or two sentences each.
- Every claim must cite its source: put the full URL of the page that supports it in
  parentheses at the end of the item. Prefer primary sources (debian.org release notes and
  announcements) over blogs and news sites.
- Only state facts you found in a source. If you could not confirm something, leave it out.
- Keep the whole answer under 400 words.
- Start with a one-line title, then the list. Nothing after the list.
