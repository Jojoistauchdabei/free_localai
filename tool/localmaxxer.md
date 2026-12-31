# LocalMaxxer Turbo (experimental, optional Linux profile)

In the regular app, "Choose engine" offers LocalMaxxer Turbo next to
llama.cpp when the engine is installed under `$PLM_LMX_ROOT` (default root
below) and the chosen file is the one its model folder links to. The separate
`tool/privatelm-localmaxxer` launcher starts an own profile in which Turbo is
the default engine. Choose a Qwen file
explicitly if needed. No automatic Qwen or cloud fallback is provided by
this adapter. Keep client approval enabled and verify model output.

The launcher uses a separate Hive profile and loopback storage on an
ephemeral port. Copy the release bundle into `$PLM_LMX_ROOT/bundle`.
The default root is `~/.local/share/privatelm-lmx-test`. Use a trusted
local directory. The launcher never installs or downloads models.

This profile targets the RX 5700 XT, Mesa Radeon Vulkan and systemd user
scopes. The locally built LocalMaxxer engine at
`engine/target/release/lmx-engine` uses upstream revision
9e79fe7884d0c8d0e74fcb51e85db691d7022f88 with the local rx5700.patch
(saved in the profile root). It caps expert RAM at 16 GiB, allows 5.5 GiB
of available VRAM and spills large allocations to mapped system memory.
The child scope limits RAM to 30 GiB and swap to 256 MiB.

Use the exact model names listed in LocalMaxxerEngine.profiles.
Each Qwen profile contains qwen4-35b-a3b with one matching GGUF.
lean/deepseek-v4.1-flash contains the two GGUF links in shard order,
starts.bin and standins.bin without drafter.bin. Check link targets
before use. Keep the original app for native generation, tools and vision.
Turbo approximates experts and may give incorrect answers. The engine
uses its own sampling defaults, effort off and 2048–4096 context tokens
for Qwen. Set PLM_LMX_RESUME_API=1 on launch to load DeepSeek and start
the loopback API.

## DeepSeek context and historical measurements

New isolated profiles default to 262144 tokens (256K) with host-backed
Vulkan allocations. Existing context choices take precedence. The engine
confirmed the configured size at load. A full 256K prompt remains untested.

- With 256K configured, one 151-token answer reached 16.64 tokens/s.
- Earlier short-context app tests reached 22.61 and 26.11 tokens/s.

These separate runs do not establish a sustained rate or isolate the effect
of context size.

Run the optional hardware tests with both PLM_LMX_ROOT and
PLM_LMX_TEST_MODELS (the original GGUF directory) set, and the release
bundle/lib on LD_LIBRARY_PATH. Run flutter test --no-pub -j 1
test/localmaxxer_test.dart with no concurrent inference. Generation is
stochastic, so check the arithmetic assertion and logs on each run.
