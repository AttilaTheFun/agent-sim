# What Metal asks of a virtual Mac's GPU

For the Metal device container macOS needs (macos/README.md): Apple's plugin for a virtual Mac's GPU
(`AppleParavirtGPUMetalIOGPUFamily`) talks to its kernel side through IOKit. `probe.swift` is a small Metal program
(`device`, `queue`, `texture`, `clear`: a render pass that clears a texture, read back; `library` and `draw`: a shader from source and a triangle with it) and `trace.py` runs it under
lldb on a real virtual Mac and writes down each IOKit call it makes, with what went in and what came back:

    swiftc -O probe.swift -o probe
    lldb -b -o "command script import trace.py" -o "pgtrace ./probe clear clear.txt"

Nothing of Apple's is kept here: the traces stay on the machine they were made on, and what was learnt from them is
written into the code that answers.

`ops.py` lists the commands of the GPU's command stream (number, size, the Metal call) from a disassembly of the
plugin: each of its encoders' methods asks for room for one command and writes its arguments there.

`display-probe.c` asks a virtual Mac's display the questions WindowServer asks its IOMobileFramebuffer connection
that only read, and prints the answers.
