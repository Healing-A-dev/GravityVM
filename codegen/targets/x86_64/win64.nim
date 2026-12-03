import std/[strutils, tables, sets]
import ../../../core/peephole

var x86_64_win64* = initTable[string, proc(d0: string, d1: string, d2: string): string]()
var rodata_counter = 0
var comp_counter = 0
var current_section = "none"
var labelCounter = 0
var currentFuncFrameAllocated = false


proc setSection(sec: string): string =
    if current_section == sec: return ""
    current_section = sec
    return "    .section " & sec & "\n"


proc fromHexStr(s: string): string =
  result = ""
  for i in countup(0, s.len - 2, 2):
    result.add(chr(parseHexInt(s[i .. i+1])))


proc resolve(arg: string): string =
    if arg.startsWith("str_"): return "$" & arg
    if arg.startsWith("$str_"): return arg
    if arg.contains("sra"): return "%rax"
    var cleanArg = arg.replace("!", "").replace("[", "").replace("]", "")
    if cleanArg == "" or cleanArg == "0" or cleanArg == "00": return "$0"

    case cleanArg
    of "r0", "%rax", "sra": return "%rax"
    of "r1", "%rdi": return "%rdi"
    of "r2", "%rsi": return "%rsi"
    of "r3", "%rdx": return "%rdx"
    of "r4", "%rcx": return "%rcx"
    of "r5", "%r8": return "%r8"
    of "r6", "%r9": return "%r9"
    of "r7", "%r10": return "%r10"
    of "r8", "%r11": return "%r11"
    of "r9", "%rbx", "srb": return "%rbx"
    of "r10", "%r12": return "%r12"
    of "r11", "%r13": return "%r13"
    of "r12", "%r14": return "%r14"
    of "r13", "%r15": return "%r15"
    of "r14": return "-8(%rbp)"
    of "r15": return "-16(%rbp)"
    of "%rsp", "rsp": return "%rsp"
    of "%rbp", "rbp": return "%rbp"
    else: discard

    if cleanArg.contains("(%rbp)"): return cleanArg.replace("$", "")
    if cleanArg.contains("(%rsp)"): return cleanArg.replace("$", "")

    if cleanArg.startsWith("$"):
        let inner = cleanArg.substr(1)
        if inner.contains("F_"): return "$" & inner
        if inner.len > 1 and inner.startsWith("0") and inner.allCharsInSet(Digits):
            return "L" & inner & "(%rip)"
        if inner.allCharsInSet(Digits): return "$" & inner
        return "L" & inner & "(%rip)"
    if cleanArg.startsWith("%"): return cleanArg.substr(1) & "(%rip)"
    if cleanArg.startsWith("@"): return "G" & cleanArg[1..^1] & "(%rip)"
    if (cleanArg.startsWith("L") or cleanArg.startsWith("B")) and not cleanArg.contains("\""): return cleanArg & "(%rip)"
    return "$" & cleanArg


proc getUniqueLabel(prefix: string): string =
  inc labelCounter
  return prefix & "_" & $labelCounter


proc isReg(op: string): bool =
  op.startsWith("%")

proc isGpr(op: string): bool =
  op.startsWith("%") and op != "%rsp" and op != "%rbp"

proc isMem(op: string): bool =
  op.contains("(")

proc isImm(op: string): bool =
  op.startsWith("$")

proc isSymAddr(op: string): bool =
  op.startsWith("$str_") or op.startsWith("$F_")

proc tryParseImm(op: string, val: var int64): bool =
  if not op.startsWith("$"): return false
  try:
    val = parseBiggestInt(op[1..^1])
    return true
  except ValueError:
    return false

proc fitsImm32(op: string): bool =
  var v: int64 = 0
  if not tryParseImm(op, v): return true
  return v >= -2147483648'i64 and v <= 2147483647'i64

proc emitMove(src, dst: string): string =
  if src == dst: return ""
  if isSymAddr(src):
    let sym = src[1..^1]
    if isReg(dst):
      return "    lea " & sym & "(%rip), " & dst & "\n"
    return "    lea " & sym & "(%rip), %r11\n    mov %r11, " & dst & "\n"
  if isMem(src) and isMem(dst):
    return "    mov " & src & ", %r11\n    mov %r11, " & dst & "\n"
  if isImm(src) and isMem(dst):
    if not fitsImm32(src):
      return "    movabs " & src & ", %r11\n    mov %r11, " & dst & "\n"
    return "    movq " & src & ", " & dst & "\n"
  if isImm(src) and isReg(dst) and not fitsImm32(src):
    return "    movabs " & src & ", " & dst & "\n"
  return "    mov " & src & ", " & dst & "\n"

proc emitCmp(s0, s1: string): string =
  if isSymAddr(s1):
    let sym = s1[1..^1]
    if isReg(s0):
      return "    lea " & sym & "(%rip), %r11\n    cmp %r11, " & s0 & "\n"
    return emitMove(s0, "%rax") & "    lea " & sym & "(%rip), %r11\n    cmp %r11, %rax\n"
  if isReg(s0) and (not isImm(s1) or fitsImm32(s1)):
    return "    cmp " & s1 & ", " & s0 & "\n"
  if isMem(s0) and isImm(s1) and fitsImm32(s1):
    return "    cmpq " & s1 & ", " & s0 & "\n"
  if s1 == "%rax" and s0 != "%rax":
    return "    mov %rax, %r11\n" & emitMove(s0, "%rax") & "    cmp %r11, %rax\n"
  var res = emitMove(s0, "%rax")
  if isImm(s1) and not fitsImm32(s1):
    res.add("    movabs " & s1 & ", %r11\n    cmp %r11, %rax\n")
  else:
    res.add("    cmp " & s1 & ", %rax\n")
  return res

proc load(arg: string, reg: string): string =
    return emitMove(resolve(arg), reg)


# --- OPCODES ---
x86_64_win64["STORE"] = proc(d0: string, d1: string, d2: string): string =
    var to_append = ""
    var dest = d0
    var src = d1
    if src == "": src = "0"
    if src.startsWith("[") and src.endsWith("]"): src = src[1..^2]

    if src == "0":
        if dest.contains("(%rbp)") or dest.startsWith("!"):
            let cleanDest = resolve(dest.replace("!", ""))
            return setSection(".text") & "    movq $0, " & cleanDest & "\n"

    if dest.startsWith("!") or dest.contains("(%rbp)"):
        let cleanDest = resolve(dest.replace("!", ""))
        to_append.add(setSection(".text"))
        to_append.add(emitMove(resolve(src), cleanDest))
        return to_append

    var safeValue = src
    if safeValue.contains("%") or safeValue.contains("$") or safeValue.contains("@"): safeValue = "0"
    to_append.add(setSection(".data"))
    if dest.startsWith("@"): to_append.add("G" & dest[1..^1] & ": .quad " & safeValue & "\n")
    elif dest.startsWith("$"): to_append.add("L" & dest[1..^1] & ": .quad " & safeValue & "\n")
    elif dest.startsWith("%"): to_append.add("B" & dest[1..^1] & ": .quad " & safeValue & "\n")
    return to_append

x86_64_win64["UPD"] = proc(d0: string, d1: string, d2: string): string =
    return setSection(".text") & emitMove(resolve(d1), resolve(d0))

x86_64_win64["LBL"] = proc(d0: string, d1: string, d2: string): string =
    var s = setSection(".text")
    var lbl = d0.replace("[", "").replace("]", "")
    if lbl == "ENTRY":
        CURRENT_FUNC_NAME = ""
        currentFuncFrameAllocated = false
        s.add("    .global _pei386_runtime_relocator\n")
        s.add("_pei386_runtime_relocator:\n")
        s.add("    ret\n\n")

        # Entrypoint
        s.add("    .global mainCRTStartup\nmainCRTStartup:\n")
        s.add("    push %rbp\n    mov %rsp, %rbp\n")

        s.add("    sub $32, %rsp\n    and $-16, %rsp\n")


        s.add("    mov $0, %rcx\n")
        s.add("    mov $0, %rdx\n")
        s.add("    mov %rbp, %r8\n")
        s.add("    call newton_init_runtime\n\n")
        return s

    if lbl in FUNC_SKIP_LABELS:
        CURRENT_FUNC_NAME = ""
        currentFuncFrameAllocated = false

    s.add(lbl & ":\n")
    if lbl.startsWith("F_"):
        CURRENT_FUNC_NAME = lbl
        currentFuncFrameAllocated = false
        s.add("    push %rbp\n    mov %rsp, %rbp\n")
        if FUNC_FRAME_INFO.hasKey(lbl):
            let info = FUNC_FRAME_INFO[lbl]
            let winTotal = (info.totalFrame + 32 + 15) and not 15
            if winTotal > 0:
                s.add("    sub $" & $winTotal & ", %rsp\n")
                currentFuncFrameAllocated = true
            for idx, reg in info.savedRegs:
                let off = info.baseOff + (idx + 1) * 8
                s.add("    mov " & reg & ", -" & $off & "(%rbp)\n")
    return s

x86_64_win64["CALL"] = proc(d0: string, d1: string, d2: string): string =
    var s = setSection(".text") & "    call " & d0.replace("[", "").replace("]", "") & "\n"
    var argCount = 0
    try: argCount = parseInt(d1)
    except: discard
    if argCount > 0: s.add("    add $" & $(argCount * 8) & ", %rsp\n")
    if d2 != "" and d2 != "00" and d2 != "0":
        let dest = resolve(d2)
        if dest != "%rax": s.add(emitMove("%rax", dest))
    return s

x86_64_win64["CALLD"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text") & load(d1, "%rax") & "    call *%rax\n"
    if d2 != "0": s.add("    add $" & $(parseInt(d2) * 8) & ", %rsp\n")
    s.add(emitMove("%rax", resolve(d0)))
    return s

x86_64_win64["RET"] = proc(d0: string, d1: string, d2: string): string =
    var s = setSection(".text")
    if d0 != "" and d0 != "0" and d0 != "00":
        let src = resolve(d0)
        if src != "%rax": s.add(emitMove(src, "%rax"))
    if CURRENT_FUNC_NAME.len > 0 and FUNC_FRAME_INFO.hasKey(CURRENT_FUNC_NAME):
        let info = FUNC_FRAME_INFO[CURRENT_FUNC_NAME]
        for idx, reg in info.savedRegs:
            let off = info.baseOff + (idx + 1) * 8
            s.add("    mov -" & $off & "(%rbp), " & reg & "\n")
    return s & "    leave\n    ret\n"

x86_64_win64["PUSH"] = proc(d0: string, d1: string, d2: string): string =
    let r = resolve(d0)
    if isSymAddr(r) or (isImm(r) and not fitsImm32(r)):
        return setSection(".text") & emitMove(r, "%r11") & "    push %r11\n"
    return setSection(".text") & "    push " & r & "\n"

x86_64_win64["GETARG"] = proc(d0: string, d1: string, d2: string): string =
    var index = 0
    try: index = parseInt(d1)
    except: discard
    return setSection(".text") & emitMove($(16 + (index * 8)) & "(%rbp)", resolve(d0))

x86_64_win64["ADD"] = proc(d0, d1, d2: string): string =
    let s0 = resolve(d0)
    let s1 = resolve(d1)
    let dst = if d2 != "" and d2 != "00" and d2 != "0": resolve(d2) else: "%rax"
    var s = setSection(".text")
    var immVal: int64 = 0
    if isGpr(s0) and isGpr(s1) and isGpr(dst):
        return s & "    lea -1(" & s0 & ", " & s1 & "), " & dst & "\n"
    if isGpr(s0) and tryParseImm(s1, immVal) and isGpr(dst):
        let delta = immVal - 1
        if delta == 0: return s & emitMove(s0, dst)
        if delta >= -2147483647'i64 and delta <= 2147483647'i64:
            if s0 == dst: return s & "    add $" & $delta & ", " & dst & "\n"
            return s & "    lea " & $delta & "(" & s0 & "), " & dst & "\n"
    if tryParseImm(s0, immVal) and isGpr(s1) and isGpr(dst):
        let delta = immVal - 1
        if delta == 0: return s & emitMove(s1, dst)
        if delta >= -2147483647'i64 and delta <= 2147483647'i64:
            if s1 == dst: return s & "    add $" & $delta & ", " & dst & "\n"
            return s & "    lea " & $delta & "(" & s1 & "), " & dst & "\n"
    if s1 == "%rax" and s0 != "%rax":
        if isImm(s0) and not fitsImm32(s0):
            s.add("    movabs " & s0 & ", %r11\n    add %r11, %rax\n")
        else:
            s.add("    add " & s0 & ", %rax\n")
        s.add("    dec %rax\n")
        s.add(emitMove("%rax", dst))
        return s
    s.add(emitMove(s0, "%rax"))
    if isImm(s1) and not fitsImm32(s1):
        s.add("    movabs " & s1 & ", %r11\n    add %r11, %rax\n")
    else:
        s.add("    add " & s1 & ", %rax\n")
    s.add("    dec %rax\n")
    s.add(emitMove("%rax", dst))
    return s

x86_64_win64["SUB"] = proc(d0, d1, d2: string): string =
    let s0 = resolve(d0)
    let s1 = resolve(d1)
    let dst = if d2 != "" and d2 != "00" and d2 != "0": resolve(d2) else: "%rax"
    var s = setSection(".text")
    var immVal: int64 = 0
    if isGpr(s0) and tryParseImm(s1, immVal) and isGpr(dst):
        let delta = 1 - immVal
        if delta == 0: return s & emitMove(s0, dst)
        if delta >= -2147483647'i64 and delta <= 2147483647'i64:
            if s0 == dst: return s & "    sub $" & $(immVal - 1) & ", " & dst & "\n"
            return s & "    lea " & $delta & "(" & s0 & "), " & dst & "\n"
    if s1 == "%rax" and s0 != "%rax":
        s.add("    mov %rax, %r11\n")
        s.add(emitMove(s0, "%rax"))
        s.add("    sub %r11, %rax\n")
        s.add("    inc %rax\n")
        s.add(emitMove("%rax", dst))
        return s
    s.add(emitMove(s0, "%rax"))
    if isImm(s1) and not fitsImm32(s1):
        s.add("    movabs " & s1 & ", %r11\n    sub %r11, %rax\n")
    else:
        s.add("    sub " & s1 & ", %rax\n")
    s.add("    inc %rax\n")
    s.add(emitMove("%rax", dst))
    return s

x86_64_win64["MUL"] = proc(d0, d1, d2: string): string =
    let s0 = resolve(d0)
    let s1 = resolve(d1)
    let dst = if d2 != "" and d2 != "00" and d2 != "0": resolve(d2) else: "%rax"
    var s = setSection(".text")
    if s1 == "%rax" and s0 != "%rax":
        s.add("    mov %rax, %r11\n" & emitMove(s0, "%rax"))
    else:
        s.add(emitMove(s0, "%rax") & emitMove(s1, "%r11"))
    return s & "    sar $1, %rax\n    sar $1, %r11\n    imul %r11, %rax\n    lea 1(%rax, %rax), %rax\n" & emitMove("%rax", dst)

x86_64_win64["DIV"] = proc(d0, d1, d2: string): string =
    let s0 = resolve(d0)
    let s1 = resolve(d1)
    let dst = if d2 != "" and d2 != "00" and d2 != "0": resolve(d2) else: "%rax"
    var s = setSection(".text")
    if s1 == "%rax" and s0 != "%rax":
        s.add("    mov %rax, %r11\n" & emitMove(s0, "%rax"))
    else:
        s.add(emitMove(s0, "%rax") & emitMove(s1, "%r11"))
    return s & "    sar $1, %rax\n    sar $1, %r11\n    cqo\n    idiv %r11\n    lea 1(%rax, %rax), %rax\n" & emitMove("%rax", dst)

x86_64_win64["IADD"] = proc(d0, d1, d2: string): string =
    let s0 = resolve(d0)
    let s1 = resolve(d1)
    let dst = if d2 != "" and d2 != "00" and d2 != "0": resolve(d2) else: "%rax"
    var s = setSection(".text")
    if isGpr(s0) and isGpr(s1) and isGpr(dst):
        return s & "    lea (" & s0 & ", " & s1 & "), " & dst & "\n"
    s.add(emitMove(s0, "%rax"))
    s.add("    add " & s1 & ", %rax\n")
    s.add(emitMove("%rax", dst))
    return s

x86_64_win64["ISUB"] = proc(d0, d1, d2: string): string =
    let dst = if d2 != "" and d2 != "00" and d2 != "0": resolve(d2) else: "%rax"
    return setSection(".text") & load(d0, "%rax") & "    sub " & resolve(d1) & ", %rax\n" & emitMove("%rax", dst)

x86_64_win64["IMUL"] = proc(d0, d1, d2: string): string =
    let dst = if d2 != "" and d2 != "00" and d2 != "0": resolve(d2) else: "%rax"
    return setSection(".text") & load(d0, "%rax") & "    imul " & resolve(d1) & ", %rax\n" & emitMove("%rax", dst)

x86_64_win64["IDIV"] = proc(d0, d1, d2: string): string =
    let dst = if d2 != "" and d2 != "00" and d2 != "0": resolve(d2) else: "%rax"
    return setSection(".text") & load(d0, "%rax") & load(d1, "%r11") & "    cqo\n    idiv %r11\n" & emitMove("%rax", dst)

x86_64_win64["INC"] = proc(d0, d1, d2: string): string = return setSection(".text") & "    addq $2, " & resolve(d0) & "\n"
x86_64_win64["DEC"] = proc(d0, d1, d2: string): string = return setSection(".text") & "    subq $2, " & resolve(d0) & "\n"

x86_64_win64["LT"] = proc(d0: string, d1: string, d2: string): string =
    let dst = if d2 != "" and d2 != "00" and d2 != "0": resolve(d2) else: "%rax"
    return setSection(".text") & emitCmp(resolve(d0), resolve(d1)) & "    setl %al\n    movzbl %al, %eax\n    lea 1(%rax, %rax), %rax\n" & emitMove("%rax", dst)

x86_64_win64["GT"] = proc(d0: string, d1: string, d2: string): string =
    let dst = if d2 != "" and d2 != "00" and d2 != "0": resolve(d2) else: "%rax"
    return setSection(".text") & emitCmp(resolve(d0), resolve(d1)) & "    setg %al\n    movzbl %al, %eax\n    lea 1(%rax, %rax), %rax\n" & emitMove("%rax", dst)

x86_64_win64["EQ"] = proc(d0: string, d1: string, d2: string): string =
    let dst = if d2 != "" and d2 != "00" and d2 != "0": resolve(d2) else: "%rax"
    return setSection(".text") & emitCmp(resolve(d0), resolve(d1)) & "    sete %al\n    movzbl %al, %eax\n    lea 1(%rax, %rax), %rax\n" & emitMove("%rax", dst)

x86_64_win64["JGE"] = proc(d0: string, d1: string, d2: string): string =
    let lbl = d2.replace("[", "").replace("]", "")
    return setSection(".text") & emitCmp(resolve(d0), resolve(d1)) & "    jge " & lbl & "\n"

x86_64_win64["JLE"] = proc(d0: string, d1: string, d2: string): string =
    let lbl = d2.replace("[", "").replace("]", "")
    return setSection(".text") & emitCmp(resolve(d0), resolve(d1)) & "    jle " & lbl & "\n"

x86_64_win64["JMP"] = proc(d0: string, d1: string, d2: string): string = return setSection(".text") & "    jmp " & d0.replace("[", "").replace("]", "") & "\n"
x86_64_win64["JNZ"] = proc(d0: string, d1: string, d2: string): string = return setSection(".text") & "    cmp $3, %rax\n    je " & d0 & "\n"
x86_64_win64["JEZ"] = proc(d0: string, d1: string, d2: string): string = return setSection(".text") & "    test %rax, %rax\n    jz " & d0.replace("[", "").replace("]", "") & "\n"
x86_64_win64["JF"] = proc(d0, d1, d2: string): string =
    let r = resolve(d0)
    let lbl = d1.replace("[", "").replace("]", "")
    var s = setSection(".text")
    if isReg(r): s.add("    cmp $1, " & r & "\n")
    elif isMem(r): s.add("    cmpq $1, " & r & "\n")
    else: s.add(emitMove(r, "%rax") & "    cmp $1, %rax\n")
    return s & "    je " & lbl & "\n"

x86_64_win64["CMP"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text") & load(d0, "%rdi") & load(d1, "%rsi") & "    call runtime_eq\n"
    if d2 != "" and d2 != "00": s.add("    mov %rax, " & resolve(d2) & "\n")
    return s

x86_64_win64["EXPO"] = proc(d0, d1, d2: string): string =
    let lbl: string = d0.replace("[","").replace("]","")
    return ".global " & lbl & "\n"

x86_64_win64["WRITE"] = proc(d0: string, d1: string, d2: string): string =
    if d0.startsWith("[\"") and d0.endsWith("\"]"):
        let lbl = "str_" & $rodata_counter
        rodata_counter.inc()
        # [WINDOWS FIX] Convert \n to \r\n for Windows WriteFile!
        return setSection(".rodata") & "    .align 8\n" & lbl & "_header:\n    .quad 1\n" & lbl & ":\n    .ascii \"" & d0[2..^3].replace("\\n", "\\r\\n") & "\"\n    .byte 0\n" & setSection(".text") & "    lea " & lbl & "(%rip), %rdi\n    call print_string\n"
    return setSection(".text") & load(d0, "%rdi") & "    call print_int\n"

x86_64_win64["EXIT"] = proc(d0: string, d1: string, d2: string): string =
    CURRENT_FUNC_NAME = ""
    currentFuncFrameAllocated = false
    return setSection(".text") & "    call F_main\n    mov $0, %rdi\n    call sys_newton_exit\n"

x86_64_win64["STR"] = proc(d0, d1, d2: string): string =
    var byteStr = ""
    var hexContent = d1.replace("[", "").replace("]", "")
    var byteCount = 0
    if hexContent.len > 0:
        for i in countup(0, hexContent.len - 2, 2):
            if i > 0: byteStr.add(", ")
            byteStr.add("0x" & hexContent[i .. i+1])
            inc byteCount
    else: byteStr = "0"
    let packedTag = ((uint64(byteCount) + 1'u64) shl 8) or 1'u64
    return setSection(".rodata") & "    .align 8\n" & resolve(d0).replace("$", "") & "_header:\n    .quad " & $packedTag & "\n" & resolve(d0).replace("$", "") & ":\n" & (if byteStr != "0": "    .byte " & byteStr & ", 0\n" else: "    .byte 0\n")

x86_64_win64["WRITES"] = proc(d0: string, d1: string, d2: string): string = return setSection(".text") & load(d0, "%rdi") & "    call print_string\n"
x86_64_win64["READ"] = proc(d0: string, d1: string, d2: string): string = return setSection(".text") & "    call read_string\n" & emitMove("%rax", resolve(d0))
x86_64_win64["NEWMAP"] = proc(d0, d1, d2: string): string = return setSection(".text") & "    call new_map\n" & emitMove("%rax", resolve(d0))
x86_64_win64["MSET"] = proc(d0: string, d1: string, d2: string): string = return setSection(".text") & load(d0, "%rdi") & load(d1, "%rsi") & load(d2, "%rdx") & "    call collection_set\n"
x86_64_win64["MGET"] = proc(d0: string, d1: string, d2: string): string = return setSection(".text") & load(d1, "%rdi") & load(d2, "%rsi") & "    call collection_get\n    mov %rax, " & resolve(d0) & "\n"
x86_64_win64["MLEN"] = proc(d0: string, d1: string, d2: string): string = return setSection(".text") & load(d1, "%rdi") & "    call collection_len\n    mov %rax, " & resolve(d0) & "\n"
x86_64_win64["MHEAD"] = proc(d0, d1, d2: string): string = return setSection(".text") & load(d1, "%rdi") & "    call map_head\n    mov %rax, " & resolve(d0) & "\n"
x86_64_win64["MKEY"] = proc(d0, d1, d2: string): string = return setSection(".text") & load(d1, "%rdi") & "    call node_key\n    mov %rax, " & resolve(d0) & "\n"
x86_64_win64["MVAL"] = proc(d0, d1, d2: string): string = return setSection(".text") & load(d1, "%rdi") & "    call node_val\n    mov %rax, " & resolve(d0) & "\n"
x86_64_win64["MNEXT"] = proc(d0, d1, d2: string): string = return setSection(".text") & load(d1, "%rdi") & "    call node_next\n    mov %rax, " & resolve(d0) & "\n"
x86_64_win64["DEL"] = proc(d0, d1, d2: string): string = return setSection(".text") & load(d0, "%rdi") & load(d1, "%rsi") & "    call collection_delete\n"
x86_64_win64["NEWARR"] = proc(d0, d1, d2: string): string = return setSection(".text") & load(d1, "%rdi") & "    call new_array\n    mov %rax, " & resolve(d0) & "\n"

x86_64_win64["FOPEN"] = proc(d0, d1, d2: string): string = return setSection(".text") & load(d1, "%rdi") & load(d2, "%rsi") & "    call file_open\n    mov %rax, " & resolve(d0) & "\n"
x86_64_win64["FWRITE"] = proc(d0, d1, d2: string): string = return setSection(".text") & load(d0, "%rdi") & load(d1, "%rsi") & "    call file_write\n"
x86_64_win64["FREAD"] = proc(d0, d1, d2: string): string = return setSection(".text") & load(d1, "%rdi") & load(d2, "%rsi") & "    call file_read\n    mov %rax, " & resolve(d0) & "\n"
x86_64_win64["READF"] = proc(d0, d1, d2: string): string = return setSection(".text") & load(d1, "%rdi") & "    call read_file\n    mov %rax, " & resolve(d0) & "\n"
x86_64_win64["FCLOSE"] = proc(d0, d1, d2: string): string = return setSection(".text") & load(d0, "%rdi") & "    call file_close\n"

x86_64_win64["ETRN"] = proc(d0, d1, d2: string): string =
    var to_append = setSection(".text")
    to_append.add("    # FFI SHIELD (WIN64)\n")
    to_append.add("    push %r10\n")
    to_append.add("    push %r11\n")
    to_append.add("    push %r15\n")
    to_append.add("    mov %rsp, %r15\n")
    to_append.add("    sub $32, %rsp\n")
    to_append.add("    and $-16, %rsp\n")
    to_append.add("    xor %rax, %rax\n")
    to_append.add("    call " & d0.replace("[","").replace("]","") & "\n")
    to_append.add("    mov %r15, %rsp\n")
    to_append.add("    pop %r15\n")
    to_append.add("    pop %r11\n")
    to_append.add("    pop %r10\n")
    to_append.add("    shl $1, %rax\n")
    to_append.add("    or $1, %rax\n")
    return to_append

x86_64_win64["ARGV"] = proc(d0, d1, d2: string): string =
    let lblSafe = "argv_safe_" & $labelCounter
    let lblDone = "argv_done_" & $labelCounter
    labelCounter.inc()
    return setSection(".text") & load(d0, "%rax") & "    sar $1, %rax\n    cmp __argc(%rip), %rax\n    jl " & lblSafe & "\n    movq $1, " & resolve(d1) & "\n    jmp " & lblDone & "\n" & lblSafe & ":\n    mov %rax, %rdi\n    call runtime_get_arg\n    mov %rax, " & resolve(d1) & "\n" & lblDone & ":\n"

x86_64_win64["CAT"] = proc(d0, d1, d2: string): string = return setSection(".text") & load(d1, "%rdi") & load(d2, "%rsi") & "    call string_concat\n    mov %rax, " & resolve(d0) & "\n"
x86_64_win64["TYPEOF"] = proc(d0, d1, d2: string): string = return setSection(".text") & load(d1, "%rdi") & "    call get_type_str\n    mov %rax, " & resolve(d0) & "\n"
x86_64_win64["MALLOC"] = proc(d0: string, d1: string, d2: string): string = return "    # [MALLOC]\n"
x86_64_win64["FREE"] = proc(d0: string, d1: string, d2: string): string = return setSection(".text") & load(d0, "%rdi") & "    call _free\n"
x86_64_win64["COPY"] = proc(d0, d1, d2: string): string = return setSection(".text") & emitMove(resolve(d0), resolve(d1))
x86_64_win64["ITS"] = proc(d0, d1, d2: string): string = return setSection(".text") & load(d1, "%rdi") & "    call runtime_to_string\n    mov %rax, " & resolve(d0) & "\n"
x86_64_win64["MOVSD"] = proc(d0, d1, d2: string): string = return setSection(".text") & "    movsd " & d0 & "(%rip), %" & d1 & "\n"
x86_64_win64["FSTORE"] = proc(d0, d1, d2: string): string = return setSection(".data") & d0 & ": .double " & d1 & "\n"

# --- NETWORKING (WIN64) ---
x86_64_win64["NET_SOCKET"] = proc(d0, d1, d2: string): string =
    return setSection(".text") & "    call socket_create\n    mov %rax, " & resolve(d0) & "\n"

x86_64_win64["NET_BIND"] = proc(d0, d1, d2: string): string =
    return setSection(".text") & load(d0, "%rdi") & load(d1, "%rsi") & "    call socket_bind\n"

x86_64_win64["NET_LISTEN"] = proc(d0, d1, d2: string): string =
    return setSection(".text") & load(d0, "%rdi") & "    call socket_listen\n"

x86_64_win64["NET_ACCEPT"] = proc(d0, d1, d2: string): string =
    return setSection(".text") & load(d1, "%rdi") & "    call socket_accept\n    mov %rax, " & resolve(d0) & "\n"

x86_64_win64["NET_WRITE"] = proc(d0, d1, d2: string): string =
    return setSection(".text") & load(d0, "%rdi") & load(d1, "%rsi") & "    call socket_write\n"

x86_64_win64["NET_CLOSE"] = proc(d0, d1, d2: string): string =
    return setSection(".text") & load(d0, "%rdi") & "    call socket_close\n"

x86_64_win64["NET_RECV"] = proc(d0, d1, d2: string): string =
    return setSection(".text") & load(d1, "%rdi") & load(d2, "%rsi") & "    call socket_read\n    mov %rax, " & resolve(d0) & "\n"

x86_64_win64["NOP"] = proc(d0: string, d1: string, d2: string): string = return "    nop\n"
x86_64_win64["__required"] = proc(d0: string, d1: string, d2: string): string = return ""
x86_64_win64["__makeTemp"] = proc(d0: string, d1: string, d2: string): string = return ""
x86_64_win64["__finalize"] = proc(d0: string, d1: string, d2: string): string = return ""
x86_64_win64["__comment"] = proc(d0: string, d1: string, d2: string): string = return "    # " & d0
x86_64_win64["MOV"] = proc(d0, d1, d2: string): string = return setSection(".text") & emitMove(resolve(d1), resolve(d0))
x86_64_win64["NSUB"] = proc(d0, d1, d2: string): string =
    if CURRENT_FUNC_NAME.len > 0 and currentFuncFrameAllocated:
        return ""
    var stackSize = 0
    try: stackSize = parseInt(resolve(d0).replace("$", ""))
    except: return setSection(".text") & "    sub " & resolve(d0) & ", %rsp\n"
    return setSection(".text") & "    sub $" & $((stackSize + 32 + 15) and not 15) & ", %rsp\n"
x86_64_win64["NADD"] = proc(d0, d1, d2: string): string =
    var stackSize = 0
    try: stackSize = parseInt(resolve(d0).replace("$", ""))
    except: return "    add " & resolve(d0) & ", %rsp\n"
    return "    add $" & $((stackSize + 32 + 15) and not 15) & ", %rsp\n"
