# Static modules
import tables
import strutils
import osproc
import os
import targets/target
import ../core/pattern
import ../core/peephole

# Language Packaging
import targets/transpiler/lua/packaging
import targets/transpiler/c/packaging
import targets/transpiler/javascript/packaging
import targets/transpiler/python/packaging

# Instance Variables
const c_version*: string = "0.0.3+21"
type OPARGUMENTS* = tuple[memory_address: string, arg0: string, arg1: string]
var
    c_cmds: Table[string, proc(d0: string, d1: string, d2: string): string] =  vm_getTarget()
    c_rodata: seq[string] = @[]
    c_text: seq[string] = @[]
    c_data: seq[string] = @[]
    c_void: seq[string] = @[]
    c_bss: seq[string] = @[]
    c_linkerfiles*: seq[string] = @[]
    c_runarguments*: seq[string] = @[]
    c_debug: bool = true
    c_clean: bool = true
    c_input*: string = ""
    c_output*: string = ""
    c_recompile: bool = false
    c_transpile: bool = false
    c_verbose*: bool = false
    c_tmp: string = "out"
    c_build: bool = false
    c_run: bool = false
    c_lang*: string = "native"
    c_backup*: string = ""
    c_c: string = ""
    c_generateObjectFile*: bool = false


# Directory Stripper
proc stripDir(file_path: string): string =
    var directory: seq[char] = @[]
    var tmp: seq[char] = @[]

    if not c_output.contains("/"):
        return file_path

    directory.add(file_path[file_path.len - 1])
    while directory[directory.len - 1] != '/':
        directory.add(file_path[file_path.len - 1 - (directory.len - 1)])

    var s: int = directory.len - 2
    while s > 0:
        tmp.add(directory[s])
        s.dec()

    return tmp.join("")


proc fancyError(): void =
    for pos, item in vm_languages[].pairs():
        if vm_languages[][pos] == c_lang:
            vm_languages[][pos] = "\e[91m\e[9m" & c_lang & "\e[0m"



# Compiler OPCODE runner
# Runs the given OPCODE and compiles it to given format
proc C*(location: string, CMD: string, d0: string, d1: string, d2: string): int {.discardable.} =
    if not c_cmds.hasKey(CMD):
        var commands: seq[string] = commandLineParams()
        var to_run: bool = false
        for pos, _ in commands.pairs():
            if commands[pos].contains("-f:"):
                to_run = true
                commands[pos] = "-b:" & c_backup
            elif commands[pos].contains("-b:"):
                commands[pos] = ""
        if to_run:
            discard execCmd("gvm " & commands.join(" "))
            quit()

        fancyError()
        echo "\e[1mgravity: <\e[91mCOMPILE-Error\e[0m\e[1m>\e[0m"
        echo "|> Reason: Invalid, unimplemented, or unsupported opcode '\e[91m" & CMD & "\e[0m'"
        echo "|> Try -b: [" & vm_languages[].join(", ") & "] to build with a different backend"
        echo "|> Try -f: [" & vm_languages[].join(", ") & "] to add a fallback backend"
        quit()

    case location
    of "TEXT":
        c_text.add(c_cmds[CMD](d0, d1, d2))
    of "BSS":
        c_bss.add(c_cmds[CMD](d0, d1, d2))
    of "DATA":
        c_data.add(c_cmds[CMD](d0, d1, d2))
    else:
        c_void.add(c_cmds[CMD](d0, d1, d2))

    return 0


# VM Accessors #
proc C_setOutputFile*(file: string): string =
    c_output = file
    return file

proc C_setInputFile*(file: string): string =
    c_input = file
    return file

proc C_setTranspile*(state: bool = false, language: string = "c"): void =
    c_cmds = vm_getTarget("transpiler", "transpiler", language)
    c_transpile = true
    c_lang = language

proc C_setDebug*(state: bool, init: bool = true): bool =
    if not state and not init:
        c_debug = state
        c_cmds["__comment"] = proc(d0: string, d1: string, d2: string): string =
            return ""
    return state

proc C_setPlatform*(arch: string, target: string): void =
    c_cmds = vm_getTarget(arch, target)

proc C_setState*(c_type: string, state: bool = false): bool {.discardable.} =
    case c_type
    of "build":
        c_build = state
    of "run":
        c_run = state
    of "recompile":
        c_recompile = state
    of "cleanup":
        c_clean = state
    else:
        echo "INVALID COMPILER VARIABLE: " & c_type
        quit()
    return state


# ASM Generator
proc C_generateASM*(): void =
    # Adding to Buffer
    c_rodata.add(c_cmds["__makeTemp"]("","",""))

    # Creating Buffers (If Necessary)
    let required_buffers: string = c_cmds["__required"]("", "", "")
    if required_buffers.contains("int: true"):
        c_bss.add("B_GIB:\n")
        c_bss.add("    .skip 128\n")
    if required_buffers.contains("str: true"):
        c_bss.add("B_GSB:\n")
        c_bss.add("    .skip 128\n")
    if required_buffers.contains("dot: true"):
        c_rodata.add("G_GDOTV:\n")
        c_rodata.add("    .ascii \".\"\n")
        c_rodata.add("G_GB10:\n")
        c_rodata.add("    .double 10.0\n")

    c_tmp = c_tmp & ".s"
    let c_out = open(c_tmp, fmWrite)
    defer: c_out.close()

    # Writing To File
    c_out.writeLine("    .file \"" & c_input & "\"")
    c_out.writeLine("    .text")
    if c_bss.len > 0:
        if not vm_target.isNil and vm_target[] == "darwin":
            c_out.writeLine("    .section __DATA,__bss")
        else:
            c_out.writeLine("    .bss")
        c_out.writeLine(c_bss.join(""))
    if c_data.len > 0 or (not c_generateObjectFile and (vm_target.isNil or vm_target[] != "darwin")):
        c_out.writeLine("    .section .data")
        if not c_generateObjectFile and (vm_target.isNil or vm_target[] != "darwin"):
            c_out.writeLine("    .align 8")
            c_out.writeLine("    .global __globals_start")
            c_out.writeLine("__globals_start:")
        if c_data.len > 0:
            c_out.writeLine(c_data.join(""))
        if not c_generateObjectFile and (vm_target.isNil or vm_target[] != "darwin"):
            c_out.writeLine("    .section .data")
            c_out.writeLine("    .align 8")
            c_out.writeLine("    .global __globals_end")
            c_out.writeLine("__globals_end:")
    let isX86 = (vm_architecture.isNil or vm_architecture[] == "" or vm_architecture[] == "amd64" or vm_architecture[] == "x86_64")
    if isX86:
        c_out.writeLine(optimizeAsmLines(c_text).join(""))
    else:
        c_out.writeLine(c_text.join(""))
    if c_rodata.len > 0:
        c_out.writeLine(c_rodata.join(""))

# Transpiler Code Generator
proc C_transpile*(): void =
    var setup: string = ""
    var comment_char: string = ""
    var entry_start: string = ""
    var entry_end: string = ""
    var entry_call: string = ""
    c_tmp = c_output

    # Setting up transpiler environment
    case c_lang
    of "lua":
        setup = lua_setup
        comment_char = lua_comment_char
        entry_start = lua_entry_start
        entry_end = lua_entry_end
        entry_call = lua_entry_call
        if not c_tmp.endsWith(".lua"): c_tmp = c_tmp & ".lua"
    of "c":
        setup = c_setup
        comment_char = c_comment_char
        entry_start = c_entry_start
        entry_end = c_entry_end
        entry_call = c_entry_call
        if not c_tmp.endsWith(".c"): c_tmp = c_tmp & ".c"
        c_c = c_compiler
    of "javascript", "js":
        setup = js_setup
        comment_char = js_comment_char
        entry_start = js_entry_start
        entry_end = js_entry_end
        entry_call = js_entry_call
        c_lang = "node"
        if not c_tmp.endsWith(".js"): c_tmp = c_tmp & ".js"
    of "python", "py":
        setup = python_setup
        comment_char = python_comment_char
        entry_start = python_entry_start
        entry_end = python_entry_end
        entry_call = python_entry_call
        c_lang = "python3"
        if not c_tmp.endsWith(".py"): c_tmp = c_tmp & ".py"
    else:
        discard

    # Generating output file
    let c_out: File = open(c_tmp, fmWrite)
    defer: c_out.close()

    # Writing shebang
    case c_lang
    of "c":
        discard
    else:
        c_out.writeLine("#!/usr/bin/env " & c_lang & "\n")

    # Writing to file
    c_out.writeLine(setup)
    c_out.writeLine(comment_char & "--| File: " & c_input & " |--" & comment_char)
    c_out.writeLine(entry_start)
    if c_data.len > 0:
        c_out.writeLine(c_data.join(""))
    c_out.writeLine(c_text.join(""))
    c_out.writeLine(c_cmds["__finalize"]("", "", ""))
    c_out.writeLine(entry_end)

    # Writing entrypoint function call
    case c_lang:
    of "c":
        discard
    else:
        c_out.writeLine("")
        c_out.writeLine(comment_char & "--| Entrypoint Call |--" & comment_char)
        c_out.writeLine(entry_call)


proc C_compile*(): int =
    var files: seq[string] = @[c_tmp, c_output, c_output & ".gvm.o"]
    var exit_code: int = 0
    var status: string = "\e[32m#assemble\e[0m "
    let arch = if vm_architecture.isNil or vm_architecture[] == "": "amd64" else: vm_architecture[]
    let target = if vm_target.isNil or vm_target[] == "": "linux" else: vm_target[]

    # Darwin (macOS x86_64 / arm64)
    if target == "darwin":
        let triple = if arch == "aarch64": "arm64-apple-darwin" else: "x86_64-apple-darwin"
        exit_code = execCmd("clang -target " & triple & " -c -o " & files[2] & " " & files[0])
        if exit_code != 0: status = "\e[91m#assemble\e[0m "
        if c_verbose: echo status & "clang -target " & triple & " -c -o " & files[2] & " " & files[0]

        if exit_code == 0 and not c_generateObjectFile:
            exit_code = execCmd("clang -target " & triple & " -o " & files[1] & " " & files[2] & " " & c_linkerfiles.join(" "))
            status = if exit_code == 0: "\e[32m#link\e[0m " else: "\e[91m#link\e[0m "
            if c_verbose: echo status & "clang -target " & triple & " -o " & files[1] & " " & files[2] & " " & c_linkerfiles.join(" ")

        if exit_code == 0 and c_generateObjectFile:
            exit_code = execCmd("cp " & files[2] & " " & files[1] & ".o")

    # AArch64 Linux
    elif arch == "aarch64" and target == "linux":
        exit_code = execCmd("clang -target aarch64-linux-gnu -c -o " & files[2] & " " & files[0])
        if exit_code != 0: status = "\e[91m#assemble\e[0m "
        if c_verbose: echo status & "clang -target aarch64-linux-gnu -c -o " & files[2] & " " & files[0]

        if exit_code == 0 and not c_generateObjectFile:
            exit_code = execCmd("clang -target aarch64-linux-gnu -o " & files[1] & " " & files[2] & " " & c_linkerfiles.join(" "))
            status = if exit_code == 0: "\e[32m#link\e[0m " else: "\e[91m#link\e[0m "
            if c_verbose: echo status & "clang -target aarch64-linux-gnu -o " & files[1] & " " & files[2] & " " & c_linkerfiles.join(" ")

        if exit_code == 0 and c_generateObjectFile:
            exit_code = execCmd("cp " & files[2] & " " & files[1] & ".o")

    # Windows (x86_64 / aarch64)
    elif target == "win64":
        if arch == "aarch64":
            exit_code = execCmd("clang -target aarch64-w64-windows-gnu -c -o " & files[2] & " " & files[0])
            if exit_code != 0: status = "\e[91m#assemble\e[0m "
            if c_verbose: echo status & "clang -target aarch64-w64-windows-gnu -c -o " & files[2] & " " & files[0]

            if exit_code == 0 and not c_generateObjectFile:
                exit_code = execCmd("clang -target aarch64-w64-windows-gnu " & files[2] & " -o " & files[1] & ".exe " & c_linkerfiles.join(" "))
                status = if exit_code == 0: "\e[32m#link\e[0m " else: "\e[91m#link\e[0m "
                if c_verbose: echo status & "clang -target aarch64-w64-windows-gnu " & files[2] & " -o " & files[1] & ".exe"
            if exit_code == 0 and c_generateObjectFile:
                exit_code = execCmd("cp " & files[2] & " " & files[1] & ".o")
        elif vm_isWin64_CPC[]:
            exit_code = execCmd("x86_64-w64-mingw32-as -o " & files[2] & " " & files[0] & " -O2")
            if exit_code != 0: status = "\e[91m#assemble\e[0m "
            if c_verbose: echo status & "x86_64-w64-mingw32-as -o " & files[2] & " " & files[0] & " -O2"

            if exit_code == 0 and not c_generateObjectFile:
                exit_code = execCmd("x86_64-w64-mingw32-gcc " & files[2] & " -o " & files[1] & ".exe " & c_linkerfiles.join(" ") & " -nostdlib -lkernel32 -lws2_32 -lbcrypt -lmswsock")
                status = if exit_code == 0: "\e[32m#link\e[0m " else: "\e[91m#link\e[0m "
                if c_verbose: echo status & "x86_64-w64-mingw32-gcc " & files[2] & " -o " & files[1] & ".exe"
            if exit_code == 0 and c_generateObjectFile:
                exit_code = execCmd("cp " & files[2] & " " & files[1] & ".o")
        else:
            exit_code = execCmd("as -o " & files[2] & " " & files[0] & " -O2")
            if exit_code != 0: status = "\e[91m#assemble\e[0m "
            if c_verbose: echo status & "as -o " & files[2] & " " & files[0] & " -O2"

            if exit_code == 0 and not c_generateObjectFile:
                exit_code = execCmd("gcc " & files[2] & " -o " & files[1] & ".exe " & c_linkerfiles.join(" ") & " -nostdlib -lkernel32 -lws2_32")
                status = if exit_code == 0: "\e[32m#link\e[0m " else: "\e[91m#link\e[0m "
                if c_verbose: echo status & "gcc " & files[2] & " -o " & files[1] & ".exe"
            if exit_code == 0 and c_generateObjectFile:
                exit_code = execCmd("cp " & files[2] & " " & files[1] & ".o")

    # Host Linux x86_64
    else:
        if c_generateObjectFile: files[2] = "_" & files[2]
        exit_code = execCmd("as -o " & files[2] & " " & files[0] & " -O2")
        if exit_code != 0: status = "\e[91m#assemble\e[0m "
        if c_verbose: echo status & "as -o " & files[2] & " " & files[0] & " -O2"

        if exit_code == 0 and not c_generateObjectFile:
            exit_code = execCmd("ld -o " & files[1] & " " & files[2] & " " & c_linkerfiles.join(" "))
            status = if exit_code == 0: "\e[32m#link\e[0m " else: "\e[91m#link\e[0m "
            if c_verbose: echo status & "ld -o " & files[1] & " " & files[2] & " " & c_linkerfiles.join(" ")

        if exit_code == 0 and c_generateObjectFile:
            exit_code = execCmd("ld -r -o " & files[1] & ".o " & files[2] & " " & c_linkerfiles.join(" "))
            status = if exit_code == 0: "\e[32m#link->object\e[0m " else: "\e[91m#link->object\e[0m "
            if c_verbose: echo status & "ld -r -o " & files[1] & ".o " & files[2] & " " & c_linkerfiles.join(" ")

    # Cleanup
    if c_clean:
        if c_generateObjectFile:
            files[2] = ""
        files[1] = ""
        status = "\e[32m#cleanup\e[0m "
        exit_code = execCmd("rm " & files.join(" "))
        if exit_code != 0: status = "\e[91m#cleanup\e[0m "
        if c_verbose: echo status & "rm " & files.join(" ")

    return exit_code


proc C_run*(): int =
    if vm_target[] == "transpiler" or c_transpile:
        var end_of_path: int = (c_output <?> stripDir(c_output)).Region[0] - 1
        var packaging_location: string = c_output[0..end_of_path]

        if end_of_path < 0:
            end_of_path = c_output.len - 1

        if packaging_location == c_output:
            packaging_location = ""

        if c_verbose:
            echo "\e[32m[Exec]\e[0m ./" & c_tmp
        return execCmd("./" & c_tmp & " " & c_runarguments.join(" "))

    var execCmdStr = if c_output.startsWith("/"): c_output else: "./" & c_output
    if (vm_target[] == "win64" or vm_target[] == "windows") and hostOS == "linux":
        execCmdStr = "wine " & execCmdStr & (if not execCmdStr.endsWith(".exe"): ".exe" else: "")
    elif (if vm_architecture.isNil: "" else: vm_architecture[]) == "aarch64" and hostCPU != "aarch64" and hostCPU != "arm64":
        execCmdStr = "qemu-aarch64 " & execCmdStr

    if c_verbose:
        echo "\e[32m#exec\e[0m " & execCmdStr
    return execCmd(execCmdStr & " " & c_runarguments.join(" "))


proc buildC(compiler: string, output_command: string = "-o"): void =
    if c_c == "":
        return

    var linkerFlags = ""
    if c_linkerfiles.len > 0:
        linkerFlags = " " & c_linkerfiles.join(" ")
    var status: int = execCmd(compiler & " " & output_command & " " & c_output & " " & c_tmp & linkerFlags)
    var tag: string = "\e[32m#" & c_c.toLowerAscii & "\e[0m"
    if status != 0:
        tag = "\e[91m#" & c_c.toLowerAscii & "\e[0m"

    if c_verbose:
        echo tag & " " & compiler & " " & output_command & " " & c_output & " " & c_tmp & linkerFlags

    if c_clean:
        tag = "\e[32m#cleanup\e[0m"
        status = execCmd("rm " & c_tmp)
        if status != 0:
            tag = "\e[91m#cleanup\e[0m"

        if c_verbose:
            echo tag & " rm " & c_tmp

    c_tmp = c_tmp[0..<(c_tmp.len - 2)]



proc C_buildProgram*(instructions: seq[string], recompile: int = 1): tuple[ERRCODE: int, Run: bool] =
    if c_transpile:
        if not c_debug and c_build:
            if recompile != 0:
                C_transpile()
                if c_lang == "c":
                    buildC(c_c)
                    discard execCmd("chmod +x " & c_output)
                else:
                    discard execCmd("chmod +x " & c_tmp)
                    if c_tmp != c_output:
                        try:
                            copyFile(c_tmp, c_output)
                            discard execCmd("chmod +x " & c_output)
                        except:
                            discard
            else:
                c_tmp = c_output

            if c_run:
                quit(C_run())
            return (ERRCODE: 0, Run: c_run)
    else:
        if not c_debug and c_build:
            if recompile == 0 and not c_recompile:
                if c_run:
                    quit(C_run())
                return (ERRCODE: 0, Run: c_run)
            else:
                C_generateASM()
                let status: int = C_compile()
                return (ERRCODE: status, Run: c_run)
    return (ERRCODE: 0, Run: false)
