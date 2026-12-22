# Overview

Host and session fingerprinting before check-in. Collects OS build, edition labels, network channel hints, and related metadata used in beacon registration.

The evasion module runs the anti-analysis gate (debugger and VM/sandbox checks) before the implant starts, controlled by the `anti_debug` and `anti_vm` build toggles.
