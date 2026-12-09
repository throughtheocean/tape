# Tape: rules for agents

## Versions

Every change to the app raises `MARKETING_VERSION` in `project.yml`, in the same piece of work, without being asked:

- a fix or a small change: the third number (0.12.0 to 0.12.1),
- a new feature or a new mode: the second number (0.12.1 to 0.13.0).

Docs-only changes do not count. Regenerate the project after the change (`xcodegen generate -q`).

Every report ends with the version and what About shows.
