## ADDED Requirements
### Requirement: ROUTE-6 — The router reads the capability record and budgets
The forge router SHALL resolve roles only when the capability record marks them
available, and SHALL enforce context-budgets.lua on /chat/completions, /v1/delegate
and /v1/experts/*.
