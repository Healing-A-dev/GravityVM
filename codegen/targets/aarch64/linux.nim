import std/[strutils, tables, sets]
import ../../../core/memory
import ../../../core/peephole

var aarch64_linux* = initTable[string, proc(d0: string, d1: string, d2: string): string]()
var rodata_counter = 0
var comp_counter = 0
var current_section = "none"
var labelCounter = 0
var currentFuncFrameAllocated = false

proc setSection(sec: string): string =
    if current_section == sec: return ""
    current_section = sec
    return "    .section " & sec & "\n"

proc resolveReg(arg: string): string =
    var clean = arg.replace("!", "").replace("[", "").replace("]", "")
    case clean
    of "r0", "%rax", "sra": return "x0"
    of "r1", "%rdi": return "x0"
    of "r2", "%rsi": return "x1"
    of "r3", "%rdx", "srd": return "x2"
    of "r4", "%rcx", "src": return "x3"
    of "r5", "%r8", "sre": return "x4"
    of "r6", "%r9": return "x5"
    of "r7", "%r10": return "x6"
    of "r8", "%r11": return "x7"
    of "r9", "%rbx", "srb": return "x19"
    of "r10", "%r12": return "x20"
    of "r11", "%r13": return "x21"
    of "r12", "%r14": return "x22"
    of "r13", "%r15": return "x23"
    of "r14": return "x24"
    of "r15": return "x25"
    else: discard
    if clean.contains("sra"): return "x0"
    if clean.contains("srb"): return "x19"
    if clean.startsWith("x") and clean.len in [2, 3]: return clean
    return ""

proc loadStackOffset(reg: string, offset: int): string =
    if offset >= -256 and offset <= 255:
        return "    ldr " & reg & ", [x29, #" & $offset & "]\n"
    elif offset > 255 and offset <= 32760 and (offset mod 8) == 0:
        return "    ldr " & reg & ", [x29, #" & $offset & "]\n"
    else:
        var res = ""
        let absOffset = abs(offset)
        if absOffset <= 4095:
            if offset < 0:
                res.add("    sub x16, x29, #" & $absOffset & "\n")
            else:
                res.add("    add x16, x29, #" & $absOffset & "\n")
        else:
            res.add("    mov x16, #" & $absOffset & "\n")
            if offset < 0:
                res.add("    sub x16, x29, x16\n")
            else:
                res.add("    add x16, x29, x16\n")
        res.add("    ldr " & reg & ", [x16]\n")
        return res

proc storeStackOffset(reg: string, offset: int): string =
    if offset >= -256 and offset <= 255:
        return "    str " & reg & ", [x29, #" & $offset & "]\n"
    elif offset > 255 and offset <= 32760 and (offset mod 8) == 0:
        return "    str " & reg & ", [x29, #" & $offset & "]\n"
    else:
        var res = ""
        let absOffset = abs(offset)
        if absOffset <= 4095:
            if offset < 0:
                res.add("    sub x16, x29, #" & $absOffset & "\n")
            else:
                res.add("    add x16, x29, #" & $absOffset & "\n")
        else:
            res.add("    mov x16, #" & $absOffset & "\n")
            if offset < 0:
                res.add("    sub x16, x29, x16\n")
            else:
                res.add("    add x16, x29, x16\n")
        res.add("    str " & reg & ", [x16]\n")
        return res

proc loadVal(arg: string, reg: string): string =
    if arg == "" or arg == "0":
        return "    mov " & reg & ", #0\n"

    let r = resolveReg(arg)
    if r != "":
        if r == reg: return ""
        return "    mov " & reg & ", " & r & "\n"

    var clean = arg.replace("!", "").replace("[", "").replace("]", "").replace("$", "")
    if clean.contains("(%rbp)") or clean.contains("(%rsp)"):
        let offsetStr = clean.replace("(%rbp)", "").replace("(%rsp)", "")
        var offset = 0
        try: offset = parseInt(offsetStr)
        except: offset = 0
        return loadStackOffset(reg, offset)

    if arg.startsWith("str_") or arg.startsWith("$str_"):
        let lbl = if arg.startsWith("$str_"): arg[1..^1] else: arg
        return "    adrp " & reg & ", " & lbl & "\n    add " & reg & ", " & reg & ", :lo12:" & lbl & "\n"

    if clean.startsWith("@"):
        let lbl = "G" & clean[1..^1]
        return "    adrp x12, " & lbl & "\n    add x12, x12, :lo12:" & lbl & "\n    ldr " & reg & ", [x12]\n"
    elif clean.startsWith("%"):
        let lbl = "B" & clean[1..^1]
        return "    adrp x12, " & lbl & "\n    add x12, x12, :lo12:" & lbl & "\n    ldr " & reg & ", [x12]\n"
    elif clean.len > 1 and clean.startsWith("0") and not clean.startsWith("-") and clean.allCharsInSet(Digits):
        let lbl = "L" & clean
        return "    adrp x12, " & lbl & "\n    add x12, x12, :lo12:" & lbl & "\n    ldr " & reg & ", [x12]\n"
    elif (clean.startsWith("L") or clean.startsWith("B")) and not clean.contains("\""):
        return "    adrp x12, " & clean & "\n    add x12, x12, :lo12:" & clean & "\n    ldr " & reg & ", [x12]\n"

    # Numeric immediate
    try:
        let val = parseInt(clean)
        if val >= 0 and val <= 65535:
            return "    mov " & reg & ", #" & $val & "\n"
        else:
            return "    ldr " & reg & ", =" & $val & "\n"
    except:
        return "    ldr " & reg & ", =" & clean & "\n"

proc storeVal(reg: string, dest: string): string =
    let r = resolveReg(dest)
    if r != "":
        if r == reg: return ""
        return "    mov " & r & ", " & reg & "\n"

    var clean = dest.replace("!", "").replace("[", "").replace("]", "").replace("$", "")
    if clean.contains("(%rbp)") or clean.contains("(%rsp)"):
        let offsetStr = clean.replace("(%rbp)", "").replace("(%rsp)", "")
        var offset = 0
        try: offset = parseInt(offsetStr)
        except: offset = 0
        return storeStackOffset(reg, offset)

    var sym = ""
    if clean.startsWith("@"): sym = "G" & clean[1..^1]
    elif clean.startsWith("%"): sym = "B" & clean[1..^1]
    elif clean.len > 1 and clean.startsWith("0") and clean.allCharsInSet(Digits): sym = "L" & clean
    elif clean.startsWith("L") or clean.startsWith("B"): sym = clean
    else: sym = "L" & clean

    return "    adrp x12, " & sym & "\n    add x12, x12, :lo12:" & sym & "\n    str " & reg & ", [x12]\n"

proc getUniqueLabel(prefix: string): string =
    inc labelCounter
    return prefix & "_" & $labelCounter

# --- OPCODES ---
aarch64_linux["STORE"] = proc(d0: string, d1: string, d2: string): string =
    var to_append = ""
    var dest = d0
    var src = d1
    if src == "": src = "0"
    if src.startsWith("[") and src.endsWith("]"): src = src[1..^2]

    if dest.startsWith("!") or dest.contains("(%rbp)") or dest.contains("(%rsp)"):
        to_append.add(setSection(".text"))
        to_append.add(loadVal(src, "x11"))
        to_append.add(storeVal("x11", dest))
        return to_append

    var safeValue = src
    if safeValue.contains("%") or safeValue.contains("$") or safeValue.contains("@"): safeValue = "0"

    to_append.add(setSection(".data"))
    if dest.startsWith("@"): to_append.add("G" & dest[1..^1] & ": .quad " & safeValue & "\n")
    elif dest.startsWith("$"): to_append.add("L" & dest[1..^1] & ": .quad " & safeValue & "\n")
    elif dest.startsWith("%"): to_append.add("B" & dest[1..^1] & ": .quad " & safeValue & "\n")
    return to_append

aarch64_linux["UPD"] = proc(d0: string, d1: string, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d1, "x11"))
    s.add(storeVal("x11", d0))
    return s

aarch64_linux["LBL"] = proc(d0: string, d1: string, d2: string): string =
    var s = setSection(".text")
    var lbl = d0.replace("[", "").replace("]", "")

    if lbl == "ENTRY" and not generateObjectFile:
        CURRENT_FUNC_NAME = ""
        currentFuncFrameAllocated = false
        s.add("    .global _start\n")
        s.add("_start:\n")
        s.add("    ldr x0, [sp]\n")
        s.add("    adrp x9, __argc\n    str x0, [x9, :lo12:__argc]\n")
        s.add("    add x1, sp, #8\n")
        s.add("    adrp x9, __sys_argv\n    str x1, [x9, :lo12:__sys_argv]\n")
        s.add("    mov x2, sp\n")
        s.add("    adrp x9, __sys_stack_base\n    str x2, [x9, :lo12:__sys_stack_base]\n")
        s.add("    b ENTRY\n")
        s.add("ENTRY:\n")
        return s
    elif lbl == "ENTRY" and generateObjectFile:
        CURRENT_FUNC_NAME = ""
        currentFuncFrameAllocated = false
        s.add("    .global ENTRY\n")

    if lbl in FUNC_SKIP_LABELS:
        CURRENT_FUNC_NAME = ""
        currentFuncFrameAllocated = false

    s.add(lbl & ":\n")
    if lbl.startsWith("F_"):
        CURRENT_FUNC_NAME = lbl
        currentFuncFrameAllocated = false
        s.add("    stp x29, x30, [sp, -16]!\n")
        s.add("    mov x29, sp\n")
        if FUNC_FRAME_INFO.hasKey(lbl):
            let info = FUNC_FRAME_INFO[lbl]
            if info.totalFrame > 0:
                if info.totalFrame <= 4095:
                    s.add("    sub sp, sp, #" & $info.totalFrame & "\n")
                else:
                    s.add("    mov x16, #" & $info.totalFrame & "\n    sub sp, sp, x16\n")
                currentFuncFrameAllocated = true
            for idx, reg in info.savedArmRegs:
                let off = info.baseOff + (idx + 1) * 8
                s.add(storeStackOffset(reg, -off))
    return s

aarch64_linux["CALL"] = proc(d0: string, d1: string, d2: string): string =
    var s = setSection(".text")
    let funcLabel = d0.replace("[", "").replace("]", "")
    s.add("    bl " & funcLabel & "\n")

    var argCount = 0
    try: argCount = parseInt(d1)
    except: discard

    if argCount > 0:
        let popBytes = (argCount * 8 + 15) and not 15
        s.add("    add sp, sp, #" & $popBytes & "\n")

    if d2 != "00" and d2 != "":
        s.add(storeVal("x0", d2))
    return s

aarch64_linux["CALLD"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d1, "x9"))
    s.add("    blr x9\n")
    if d2 != "0" and d2 != "":
        let popBytes = (parseInt(d2) * 8 + 15) and not 15
        s.add("    add sp, sp, #" & $popBytes & "\n")
    s.add(storeVal("x0", d0))
    return s

aarch64_linux["RET"] = proc(d0: string, d1: string, d2: string): string =
    var s = setSection(".text")
    if d0 != "" and d0 != "0" and d0 != "00":
        s.add(loadVal(d0, "x0"))
    if CURRENT_FUNC_NAME.len > 0 and FUNC_FRAME_INFO.hasKey(CURRENT_FUNC_NAME):
        let info = FUNC_FRAME_INFO[CURRENT_FUNC_NAME]
        for idx, reg in info.savedArmRegs:
            let off = info.baseOff + (idx + 1) * 8
            s.add(loadStackOffset(reg, -off))
    s.add("    mov sp, x29\n")
    s.add("    ldp x29, x30, [sp], 16\n")
    s.add("    ret\n")
    return s

aarch64_linux["PUSH"] = proc(d0: string, d1: string, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d0, "x9"))
    s.add("    str x9, [sp, -16]!\n")
    return s

aarch64_linux["GETARG"] = proc(d0: string, d1: string, d2: string): string =
    var index = 0
    try: index = parseInt(d1)
    except: discard
    let offset = 16 + (index * 16)
    var s = setSection(".text")
    s.add("    ldr x0, [x29, #" & $offset & "]\n")
    s.add(storeVal("x0", d0))
    return s

aarch64_linux["EXPO"] = proc(d0, d1, d2: string): string =
    return ".global " & d0.replace("[","").replace("]","") & "\n"

aarch64_linux["ETRN"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add("    # FFI SHIELD (AARCH64)\n")
    s.add("    stp x19, x20, [sp, -16]!\n")
    s.add("    bl " & d0.replace("[","").replace("]","") & "\n")
    s.add("    ldp x19, x20, [sp], 16\n")
    s.add("    lsl x0, x0, #1\n")
    s.add("    orr x0, x0, #1\n")
    return s

# --- ARITHMETIC ---
aarch64_linux["ADD"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d0, "x0"))
    s.add(loadVal(d1, "x9"))
    s.add("    add x0, x0, x9\n")
    s.add("    sub x0, x0, #1\n")
    if d2 != "" and d2 != "00" and d2 != "0":
        s.add(storeVal("x0", d2))
    return s

aarch64_linux["SUB"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d0, "x0"))
    s.add(loadVal(d1, "x9"))
    s.add("    sub x0, x0, x9\n")
    s.add("    add x0, x0, #1\n")
    if d2 != "" and d2 != "00" and d2 != "0":
        s.add(storeVal("x0", d2))
    return s

aarch64_linux["MUL"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d0, "x0"))
    s.add("    asr x0, x0, #1\n")
    s.add(loadVal(d1, "x9"))
    s.add("    asr x9, x9, #1\n")
    s.add("    mul x0, x0, x9\n")
    s.add("    lsl x0, x0, #1\n")
    s.add("    orr x0, x0, #1\n")
    if d2 != "" and d2 != "00" and d2 != "0":
        s.add(storeVal("x0", d2))
    return s

aarch64_linux["DIV"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d0, "x0"))
    s.add("    asr x0, x0, #1\n")
    s.add(loadVal(d1, "x9"))
    s.add("    asr x9, x9, #1\n")
    s.add("    sdiv x0, x0, x9\n")
    s.add("    lsl x0, x0, #1\n")
    s.add("    orr x0, x0, #1\n")
    if d2 != "" and d2 != "00" and d2 != "0":
        s.add(storeVal("x0", d2))
    return s

aarch64_linux["IADD"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d0, "x0"))
    s.add(loadVal(d1, "x9"))
    s.add("    add x0, x0, x9\n")
    if d2 != "" and d2 != "00" and d2 != "0":
        s.add(storeVal("x0", d2))
    return s

aarch64_linux["ISUB"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d0, "x0"))
    s.add(loadVal(d1, "x9"))
    s.add("    sub x0, x0, x9\n")
    if d2 != "" and d2 != "00" and d2 != "0":
        s.add(storeVal("x0", d2))
    return s

aarch64_linux["IMUL"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d0, "x0"))
    s.add(loadVal(d1, "x9"))
    s.add("    mul x0, x0, x9\n")
    if d2 != "" and d2 != "00" and d2 != "0":
        s.add(storeVal("x0", d2))
    return s

aarch64_linux["IDIV"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d0, "x0"))
    s.add(loadVal(d1, "x9"))
    s.add("    sdiv x0, x0, x9\n")
    if d2 != "" and d2 != "00" and d2 != "0":
        s.add(storeVal("x0", d2))
    return s

aarch64_linux["INC"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d0, "x9"))
    s.add("    add x9, x9, #2\n")
    s.add(storeVal("x9", d0))
    return s

aarch64_linux["DEC"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d0, "x9"))
    s.add("    sub x9, x9, #2\n")
    s.add(storeVal("x9", d0))
    return s

# --- LOGIC & COMPARISON ---
aarch64_linux["LT"] = proc(d0: string, d1: string, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d0, "x9"))
    s.add(loadVal(d1, "x10"))
    s.add("    cmp x9, x10\n")
    s.add("    cset x0, lt\n")
    s.add("    lsl x0, x0, #1\n")
    s.add("    orr x0, x0, #1\n")
    s.add(storeVal("x0", d2))
    return s

aarch64_linux["GT"] = proc(d0: string, d1: string, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d0, "x9"))
    s.add(loadVal(d1, "x10"))
    s.add("    cmp x9, x10\n")
    s.add("    cset x0, gt\n")
    s.add("    lsl x0, x0, #1\n")
    s.add("    orr x0, x0, #1\n")
    s.add(storeVal("x0", d2))
    return s

aarch64_linux["EQ"] = proc(d0: string, d1: string, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d0, "x9"))
    s.add(loadVal(d1, "x10"))
    s.add("    cmp x9, x10\n")
    s.add("    cset x0, eq\n")
    s.add("    lsl x0, x0, #1\n")
    s.add("    orr x0, x0, #1\n")
    s.add(storeVal("x0", d2))
    return s

aarch64_linux["JGE"] = proc(d0: string, d1: string, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d0, "x9"))
    s.add(loadVal(d1, "x10"))
    s.add("    cmp x9, x10\n")
    s.add("    b.ge " & d2.replace("[", "").replace("]", "") & "\n")
    return s

aarch64_linux["JLE"] = proc(d0: string, d1: string, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d0, "x9"))
    s.add(loadVal(d1, "x10"))
    s.add("    cmp x9, x10\n")
    s.add("    b.le " & d2.replace("[", "").replace("]", "") & "\n")
    return s

# --- Control Flow ---
aarch64_linux["JMP"] = proc(d0: string, d1: string, d2: string): string =
    return setSection(".text") & "    b " & d0.replace("[", "").replace("]", "") & "\n"

aarch64_linux["JNZ"] = proc(d0: string, d1: string, d2: string): string =
    var s = setSection(".text")
    s.add("    cmp x0, #3\n")
    s.add("    b.eq " & d0.replace("[", "").replace("]", "") & "\n")
    return s

aarch64_linux["JEZ"] = proc(d0: string, d1: string, d2: string): string =
    return setSection(".text") & "    cbz x0, " & d0.replace("[", "").replace("]", "") & "\n"

aarch64_linux["JF"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d0, "x0"))
    s.add("    cmp x0, #1\n")
    s.add("    b.eq " & d1.replace("[", "").replace("]", "") & "\n")
    return s

aarch64_linux["CMP"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d0, "x0"))
    s.add(loadVal(d1, "x1"))
    s.add("    bl runtime_eq\n")
    if d2 != "" and d2 != "00":
        s.add(storeVal("x0", d2))
    return s

# --- IO & META ---
aarch64_linux["WRITE"] = proc(d0: string, d1: string, d2: string): string =
    if d0.startsWith("[\"") and d0.endsWith("\"]"):
        let content = d0[2..^3].replace("\\n", "\\n")
        let lbl = "str_" & $rodata_counter
        rodata_counter.inc()
        var s = setSection(".rodata")
        s.add(lbl & ":\n    .asciz \"" & content & "\"\n")
        s.add(setSection(".text"))
        s.add("    adrp x0, " & lbl & "\n    add x0, x0, :lo12:" & lbl & "\n")
        s.add("    bl print_string\n")
        return s

    var s = setSection(".text")
    s.add(loadVal(d0, "x0"))
    s.add("    bl print_int\n")
    return s

aarch64_linux["EXIT"] = proc(d0: string, d1: string, d2: string): string =
    CURRENT_FUNC_NAME = ""
    currentFuncFrameAllocated = false
    var s = setSection(".text")
    s.add("    bl F_main\n")
    if not generateObjectFile:
        s.add("    mov x0, #0\n")
        s.add("    bl exit_program\n")
    else:
        s.add("    mov x0, #0\n")
        s.add("    ret\n")
    return s

aarch64_linux["STR"] = proc(d0, d1, d2: string): string =
    var s = setSection(".rodata")
    let label = d0.replace("[", "").replace("]", "").replace("$", "")
    var hexContent = d1.replace("[", "").replace("]", "")
    var byteStr = ""
    var byteCount = 0

    if hexContent.len > 0:
        for i in countup(0, hexContent.len - 2, 2):
            if i > 0: byteStr.add(", ")
            byteStr.add("0x" & hexContent[i .. i+1])
            inc byteCount
    else:
        byteStr = "0"

    let packedTag = ((uint64(byteCount) + 1'u64) shl 8) or 1'u64
    s.add("    .align 3\n")
    s.add(label & "_header:\n")
    s.add("    .quad " & $packedTag & "\n")
    s.add(label & ":\n")
    if byteStr != "0":
        s.add("    .byte " & byteStr & ", 0\n")
    else:
        s.add("    .byte 0\n")
    return s

aarch64_linux["WRITES"] = proc(d0: string, d1: string, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d0, "x0"))
    s.add("    bl print_string\n")
    return s

aarch64_linux["READ"] = proc(d0: string, d1: string, d2: string): string =
    var s = setSection(".text")
    s.add("    bl read_string\n")
    s.add(storeVal("x0", d0))
    return s

# --- MAP / ARRAY OPERATIONS ---
aarch64_linux["NEWMAP"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add("    mov x0, #16\n")
    s.add("    bl _malloc\n")
    s.add("    mov x9, #2\n    str x9, [x0]\n")
    s.add("    add x0, x0, #8\n")
    s.add("    mov x9, #0\n    str x9, [x0]\n")
    s.add(storeVal("x0", d0))
    return s

aarch64_linux["MSET"] = proc(d0: string, d1: string, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d0, "x0"))
    s.add(loadVal(d1, "x1"))
    s.add(loadVal(d2, "x2"))
    s.add("    bl collection_set\n")
    return s

aarch64_linux["MGET"] = proc(d0: string, d1: string, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d1, "x0"))
    s.add(loadVal(d2, "x1"))
    s.add("    bl collection_get\n")
    s.add(storeVal("x0", d0))
    return s

aarch64_linux["MLEN"] = proc(d0: string, d1: string, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d1, "x0"))
    s.add("    bl collection_len\n")
    s.add(storeVal("x0", d0))
    return s

aarch64_linux["MHEAD"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d1, "x0"))
    s.add("    bl map_head\n")
    s.add(storeVal("x0", d0))
    return s

aarch64_linux["MKEY"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d1, "x0"))
    s.add("    bl node_key\n")
    s.add(storeVal("x0", d0))
    return s

aarch64_linux["MVAL"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d1, "x0"))
    s.add("    bl node_val\n")
    s.add(storeVal("x0", d0))
    return s

aarch64_linux["MNEXT"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d1, "x0"))
    s.add("    bl node_next\n")
    s.add(storeVal("x0", d0))
    return s

aarch64_linux["DEL"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d0, "x0"))
    s.add(loadVal(d1, "x1"))
    s.add("    bl map_delete\n")
    return s

aarch64_linux["NEWARR"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d1, "x0"))
    s.add("    bl new_array\n")
    s.add(storeVal("x0", d0))
    return s

# --- FILE I/O OPERATIONS ---
aarch64_linux["FOPEN"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d1, "x0"))
    s.add(loadVal(d2, "x1"))
    s.add("    asr x1, x1, #1\n")
    s.add("    mov x2, #420\n")
    s.add("    bl file_open\n")
    s.add("    lsl x0, x0, #1\n")
    s.add("    orr x0, x0, #1\n")
    s.add(storeVal("x0", d0))
    return s

aarch64_linux["FWRITE"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d0, "x0"))
    s.add("    asr x0, x0, #1\n")
    s.add(loadVal(d1, "x1"))
    s.add("    bl file_write\n")
    return s

aarch64_linux["FREAD"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d1, "x0"))
    s.add("    asr x0, x0, #1\n")
    s.add(loadVal(d2, "x1"))
    s.add("    asr x1, x1, #1\n")
    s.add("    bl file_read\n")
    s.add(storeVal("x0", d0))
    return s

aarch64_linux["READF"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d1, "x0"))
    s.add("    bl read_file\n")
    s.add(storeVal("x0", d0))
    return s

aarch64_linux["FCLOSE"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d0, "x0"))
    s.add("    asr x0, x0, #1\n")
    s.add("    bl file_close\n")
    return s

# --- ARGV ---
aarch64_linux["ARGV"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    let lblSafe = getUniqueLabel("argv_safe")
    let lblDone = getUniqueLabel("argv_done")

    s.add(loadVal(d0, "x0"))
    s.add("    asr x0, x0, #1\n")
    s.add("    adrp x9, __argc\n    ldr x9, [x9, :lo12:__argc]\n")
    s.add("    cmp x0, x9\n")
    s.add("    b.lt " & lblSafe & "\n")
    s.add("    mov x9, #1\n")
    s.add(storeVal("x9", d1))
    s.add("    b " & lblDone & "\n")
    s.add(lblSafe & ":\n")
    s.add("    bl runtime_get_arg\n")
    s.add(storeVal("x0", d1))
    s.add(lblDone & ":\n")
    return s

aarch64_linux["CAT"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d1, "x0"))
    s.add(loadVal(d2, "x1"))
    s.add("    bl string_concat\n")
    s.add(storeVal("x0", d0))
    return s

aarch64_linux["TYPEOF"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d1, "x0"))
    s.add("    bl get_type_str\n")
    s.add(storeVal("x0", d0))
    return s

aarch64_linux["MALLOC"] = proc(d0: string, d1: string, d2: string): string = return "    # [MALLOC]\n"
aarch64_linux["FREE"] = proc(d0: string, d1: string, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d0, "x0"))
    s.add("    bl _free\n")
    return s

aarch64_linux["COPY"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d0, "x0"))
    s.add(storeVal("x0", d1))
    return s

aarch64_linux["ITS"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d1, "x0"))
    s.add("    bl runtime_to_string\n")
    s.add(storeVal("x0", d0))
    return s

aarch64_linux["MOVSD"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add("    adrp x12, " & d0 & "\n    ldr d0, [x12, :lo12:" & d0 & "]\n")
    return s

aarch64_linux["FSTORE"] = proc(d0, d1, d2: string): string =
    var s = setSection(".data")
    s.add(d0 & ": .double " & d1 & "\n")
    return s

# --- NETWORKING ---
aarch64_linux["NET_SOCKET"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add("    bl socket_create\n")
    s.add(storeVal("x0", d0))
    return s

aarch64_linux["NET_BIND"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d0, "x0"))
    s.add(loadVal(d1, "x1"))
    s.add("    bl socket_bind\n")
    return s

aarch64_linux["NET_LISTEN"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d0, "x0"))
    s.add("    bl socket_listen\n")
    return s

aarch64_linux["NET_ACCEPT"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d1, "x0"))
    s.add("    bl socket_accept\n")
    s.add(storeVal("x0", d0))
    return s

aarch64_linux["NET_WRITE"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d0, "x0"))
    s.add(loadVal(d1, "x1"))
    s.add("    bl socket_write\n")
    return s

aarch64_linux["NET_CLOSE"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d0, "x0"))
    s.add("    bl socket_close\n")
    return s

aarch64_linux["NET_RECV"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d1, "x0"))
    s.add(loadVal(d2, "x1"))
    s.add("    bl socket_read\n")
    s.add(storeVal("x0", d0))
    return s

aarch64_linux["NOP"] = proc(d0: string, d1: string, d2: string): string = return "    nop\n"
aarch64_linux["__required"] = proc(d0: string, d1: string, d2: string): string = return ""
aarch64_linux["__makeTemp"] = proc(d0: string, d1: string, d2: string): string = return ""
aarch64_linux["__finalize"] = proc(d0: string, d1: string, d2: string): string = return ""
aarch64_linux["__comment"] = proc(d0: string, d1: string, d2: string): string =
    DebugInformation.add("    " & d1 & ": " & d2)
    return "    # " & d0

aarch64_linux["MOV"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(loadVal(d1, "x9"))
    s.add(storeVal("x9", d0))
    return s

aarch64_linux["NSUB"] = proc(d0, d1, d2: string): string =
    if CURRENT_FUNC_NAME.len > 0 and currentFuncFrameAllocated:
        return ""
    var size = 0
    try: size = parseInt(d0.replace("$", ""))
    except: size = 16
    let aligned = (size + 15) and not 15
    return setSection(".text") & "    sub sp, sp, #" & $aligned & "\n"

aarch64_linux["NADD"] = proc(d0, d1, d2: string): string =
    var size = 0
    try: size = parseInt(d0.replace("$", ""))
    except: size = 16
    let aligned = (size + 15) and not 15
    return setSection(".text") & "    add sp, sp, #" & $aligned & "\n"
