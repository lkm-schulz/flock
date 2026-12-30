---
name: performance
description: Use when investigating responsiveness, optimizing Flock, or evaluating a performance claim.
---

# Performance

- Reproduce a specific interaction such as switching between long conversations. Record the workload, build configuration, hardware, and operating system.
- Profile with Instruments or existing signposts. Locate work on the main thread and identify repeated parsing, layout, or rendering.
- Measure the user-visible outcome, such as time to first visible message or scroll stalls. Keep inputs and machine conditions comparable.
- Discard warmup runs and alternate baseline and candidate builds. Collect at least ten samples per build and more when results vary widely.
- Report sample counts, medians, spread, and effect size. Check statistical significance before claiming an improvement. Report inconclusive results plainly.
- Recheck correctness under the same load, including message order, scroll position, and peak memory.
