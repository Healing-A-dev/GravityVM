import std/[strutils, tables, sets]
import ../../../core/memory
import ../../../core/peephole

var x86_64_darwin* = initTable[string, proc(d0: string, d1: string, d2: string): string]()
var rodata_counter = 0
var comp_counter = 0
var current_section = "none"
var labelCounter = 0
var currentFuncFrameAllocated = false

proc setSection(sec: string): string =
    if current_section == sec: return ""
    current_section = sec
    case sec
    of ".text": return "    .section __TEXT,__text\n"
    of ".data": return "    .section __DATA,__data\n"
    of ".rodata": return "    .section __TEXT,__cstring,cstring_literals\n"
    of ".bss": return "    .section __DATA,__bss\n"
    else: return "    .section " & sec & "\n"

proc resolve(arg: string): string =
    if arg == "" or arg == "0" or arg == "00": return "$0"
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
        try:
            discard parseInt(inner)
            if inner.len > 1 and inner.startsWith("0") and not inner.startsWith("-") and inner != "00":
                return "L" & inner & "(%rip)"
            return "$" & inner
        except ValueError:
            return "L" & inner & "(%rip)"

    if cleanArg.startsWith("%"): return "B" & cleanArg.substr(1) & "(%rip)"
    if cleanArg.startsWith("@"): return "G" & cleanArg[1..^1] & "(%rip)"
    if (cleanArg.startsWith("L") or cleanArg.startsWith("B")) and not cleanArg.contains("\"") and cleanArg != "L00": return cleanArg & "(%rip)"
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
  op.startsWith("$str_") or op.startsWith("str_") or op.startsWith("$F_")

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

proc mov(src: string, dst: string): string =
  if src == dst: return ""
  if isSymAddr(src):
    let sym = if src.startsWith("$"): src[1..^1] else: src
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
    let sym = if s1.startsWith("$"): s1[1..^1] else: s1
    if isReg(s0):
      return "    lea " & sym & "(%rip), %r11\n    cmp %r11, " & s0 & "\n"
    return mov(s0, "%rax") & "    lea " & sym & "(%rip), %r11\n    cmp %r11, %rax\n"
  if isReg(s0) and (not isImm(s1) or fitsImm32(s1)):
    return "    cmp " & s1 & ", " & s0 & "\n"
  if isMem(s0) and isImm(s1) and fitsImm32(s1):
    return "    cmpq " & s1 & ", " & s0 & "\n"
  if s1 == "%rax" and s0 != "%rax":
    return "    mov %rax, %r11\n" & mov(s0, "%rax") & "    cmp %r11, %rax\n"
  var res = mov(s0, "%rax")
  if isImm(s1) and not fitsImm32(s1):
    res.add("    movabs " & s1 & ", %r11\n    cmp %r11, %rax\n")
  else:
    res.add("    cmp " & s1 & ", %rax\n")
  return res

# --- OPCODES ---
x86_64_darwin["STORE"] = proc(d0: string, d1: string, d2: string): string =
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
        to_append.add(mov(resolve(src), cleanDest))
        return to_append

    var safeValue = src
    if safeValue.contains("%") or safeValue.contains("$") or safeValue.contains("@"): safeValue = "0"

    to_append.add(setSection(".data"))
    if dest.startsWith("@"): to_append.add("G" & dest[1..^1] & ": .quad " & safeValue & "\n")
    elif dest.startsWith("$"): to_append.add("L" & dest[1..^1] & ": .quad " & safeValue & "\n")
    elif dest.startsWith("%"): to_append.add("B" & dest[1..^1] & ": .quad " & safeValue & "\n")
    return to_append

x86_64_darwin["UPD"] = proc(d0: string, d1: string, d2: string): string =
    return setSection(".text") & mov(resolve(d1), resolve(d0))

x86_64_darwin["LBL"] = proc(d0: string, d1: string, d2: string): string =
    var to_append: string = ""
    var lbl = d0.replace("[", "").replace("]", "")

    to_append.add(setSection(".text"))

    if lbl == "ENTRY" and not generateObjectFile:
        CURRENT_FUNC_NAME = ""
        currentFuncFrameAllocated = false
        to_append.add("    .global _main\n")
        to_append.add("_main:\n")
        to_append.add("    push %rbp\n")
        to_append.add("    mov %rsp, %rbp\n")
        to_append.add("    mov %rdi, _argc(%rip)\n")
        to_append.add("    mov %rsi, _sys_argv(%rip)\n")
        to_append.add("    mov %rsp, _sys_stack_base(%rip)\n")
        return to_append
    elif lbl == "ENTRY" and generateObjectFile:
        CURRENT_FUNC_NAME = ""
        currentFuncFrameAllocated = false
        to_append.add("    .global _ENTRY\n")
        to_append.add("_ENTRY:\n")
        return to_append

    if lbl in FUNC_SKIP_LABELS:
        CURRENT_FUNC_NAME = ""
        currentFuncFrameAllocated = false

    to_append.add(lbl & ":\n")

    if lbl.startsWith("F_"):
        CURRENT_FUNC_NAME = lbl
        currentFuncFrameAllocated = false
        to_append.add("    push %rbp\n")
        to_append.add("    mov %rsp, %rbp\n")
        if FUNC_FRAME_INFO.hasKey(lbl):
            let info = FUNC_FRAME_INFO[lbl]
            if info.totalFrame > 0:
                to_append.add("    sub $" & $info.totalFrame & ", %rsp\n")
                currentFuncFrameAllocated = true
            for idx, reg in info.savedRegs:
                let off = info.baseOff + (idx + 1) * 8
                to_append.add("    mov " & reg & ", -" & $off & "(%rbp)\n")
    return to_append

x86_64_darwin["CALL"] = proc(d0: string, d1: string, d2: string): string =
    var s = setSection(".text")
    let funcLabel = d0.replace("[", "").replace("]", "")
    let sym = if not funcLabel.startsWith("_") and not funcLabel.startsWith("F_") and not funcLabel.startsWith("L") and not funcLabel.startsWith("*"): "_" & funcLabel else: funcLabel

    s.add("    call " & sym & "\n")

    var argCount = 0
    try: argCount = parseInt(d1)
    except: discard

    if argCount > 0:
        s.add("    add $" & $(argCount * 8) & ", %rsp\n")

    if d2 != "" and d2 != "00" and d2 != "0":
        let dest = resolve(d2)
        if dest != "%rax": s.add(mov("%rax", dest))
    return s

x86_64_darwin["CALLD"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(mov(resolve(d1), "%rax"))
    s.add("    call *%rax\n")

    if d2 != "0":
        let popSize = parseInt(d2) * 8
        s.add("    add $" & $popSize & ", %rsp\n")

    s.add(mov("%rax", resolve(d0)))
    return s

x86_64_darwin["RET"] = proc(d0: string, d1: string, d2: string): string =
    var to_append = setSection(".text")
    if d0 != "" and d0 != "0" and d0 != "00":
        to_append.add(mov(resolve(d0), "%rax"))
    if CURRENT_FUNC_NAME.len > 0 and FUNC_FRAME_INFO.hasKey(CURRENT_FUNC_NAME):
        let info = FUNC_FRAME_INFO[CURRENT_FUNC_NAME]
        for idx, reg in info.savedRegs:
            let off = info.baseOff + (idx + 1) * 8
            to_append.add("    mov -" & $off & "(%rbp), " & reg & "\n")
    to_append.add("    leave\n    ret\n")
    return to_append

x86_64_darwin["PUSH"] = proc(d0: string, d1: string, d2: string): string =
    let r = resolve(d0)
    if isSymAddr(r) or (isImm(r) and not fitsImm32(r)):
        return setSection(".text") & mov(r, "%r11") & "    push %r11\n"
    return setSection(".text") & "    push " & r & "\n"

x86_64_darwin["GETARG"] = proc(d0: string, d1: string, d2: string): string =
    var index = 0
    try: index = parseInt(d1)
    except: discard
    let offset = 16 + (index * 8)
    let src = $offset & "(%rbp)"
    return setSection(".text") & mov(src, resolve(d0))

x86_64_darwin["EXPO"] = proc(d0, d1, d2: string): string =
    let lbl: string = d0.replace("[","").replace("]","")
    return ".global " & lbl & "\n"

x86_64_darwin["ETRN"] = proc(d0, d1, d2: string): string =
    var to_append: string = ""
    to_append.add("    # FFI SHIELD (DARWIN)\n")
    to_append.add("    push %r10\n")
    to_append.add("    push %r11\n")
    to_append.add("    push %r15\n")
    to_append.add("    mov %rsp, %r15\n")
    to_append.add("    and $-16, %rsp\n")
    to_append.add("    xor %rax, %rax\n")
    to_append.add("    call _" & d0.replace("[","").replace("]","") & "\n")
    to_append.add("    mov %r15, %rsp\n")
    to_append.add("    pop %r15\n")
    to_append.add("    pop %r11\n")
    to_append.add("    pop %r10\n")
    to_append.add("    shl $1, %rax\n")
    to_append.add("    or $1, %rax\n")
    return to_append

# --- ARITHMETIC ---
x86_64_darwin["ADD"] = proc(d0, d1, d2: string): string =
    let s0 = resolve(d0)
    let s1 = resolve(d1)
    let dst = if d2 != "" and d2 != "00" and d2 != "0": resolve(d2) else: "%rax"
    var s = setSection(".text")
    var immVal: int64 = 0
    if isGpr(s0) and isGpr(s1) and isGpr(dst):
        return s & "    lea -1(" & s0 & ", " & s1 & "), " & dst & "\n"
    if isGpr(s0) and tryParseImm(s1, immVal) and isGpr(dst):
        let delta = immVal - 1
        if delta == 0: return s & mov(s0, dst)
        if delta >= -2147483647'i64 and delta <= 2147483647'i64:
            if s0 == dst: return s & "    add $" & $delta & ", " & dst & "\n"
            return s & "    lea " & $delta & "(" & s0 & "), " & dst & "\n"
    if tryParseImm(s0, immVal) and isGpr(s1) and isGpr(dst):
        let delta = immVal - 1
        if delta == 0: return s & mov(s1, dst)
        if delta >= -2147483647'i64 and delta <= 2147483647'i64:
            if s1 == dst: return s & "    add $" & $delta & ", " & dst & "\n"
            return s & "    lea " & $delta & "(" & s1 & "), " & dst & "\n"
    if s1 == "%rax" and s0 != "%rax":
        if isImm(s0) and not fitsImm32(s0):
            s.add("    movabs " & s0 & ", %r11\n    add %r11, %rax\n")
        else:
            s.add("    add " & s0 & ", %rax\n")
        s.add("    dec %rax\n")
        s.add(mov("%rax", dst))
        return s
    s.add(mov(s0, "%rax"))
    if isImm(s1) and not fitsImm32(s1):
        s.add("    movabs " & s1 & ", %r11\n    add %r11, %rax\n")
    else:
        s.add("    add " & s1 & ", %rax\n")
    s.add("    dec %rax\n")
    s.add(mov("%rax", dst))
    return s

x86_64_darwin["SUB"] = proc(d0, d1, d2: string): string =
    let s0 = resolve(d0)
    let s1 = resolve(d1)
    let dst = if d2 != "" and d2 != "00" and d2 != "0": resolve(d2) else: "%rax"
    var s = setSection(".text")
    var immVal: int64 = 0
    if isGpr(s0) and tryParseImm(s1, immVal) and isGpr(dst):
        let delta = 1 - immVal
        if delta == 0: return s & mov(s0, dst)
        if delta >= -2147483647'i64 and delta <= 2147483647'i64:
            if s0 == dst: return s & "    sub $" & $(immVal - 1) & ", " & dst & "\n"
            return s & "    lea " & $delta & "(" & s0 & "), " & dst & "\n"
    if s1 == "%rax" and s0 != "%rax":
        s.add("    mov %rax, %r11\n")
        s.add(mov(s0, "%rax"))
        s.add("    sub %r11, %rax\n")
        s.add("    inc %rax\n")
        s.add(mov("%rax", dst))
        return s
    s.add(mov(s0, "%rax"))
    if isImm(s1) and not fitsImm32(s1):
        s.add("    movabs " & s1 & ", %r11\n    sub %r11, %rax\n")
    else:
        s.add("    sub " & s1 & ", %rax\n")
    s.add("    inc %rax\n")
    s.add(mov("%rax", dst))
    return s

x86_64_darwin["MUL"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text") &
           mov(resolve(d0), "%rax") &
           "    sar $1, %rax\n" &
           mov(resolve(d1), "%r11") &
           "    sar $1, %r11\n" &
           "    imul %r11, %rax\n" &
           "    shl $1, %rax\n" &
           "    or $1, %rax\n"
    if d2 != "" and d2 != "00" and d2 != "0":
        let dest = resolve(d2)
        if dest != "%rax":
            s.add(mov("%rax", dest))
    return s

x86_64_darwin["DIV"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text") &
           mov(resolve(d0), "%rax") &
           "    sar $1, %rax\n" &
           mov(resolve(d1), "%r11") &
           "    sar $1, %r11\n" &
           "    cqo\n" &
           "    idiv %r11\n" &
           "    shl $1, %rax\n" &
           "    or $1, %rax\n"
    if d2 != "" and d2 != "00" and d2 != "0":
        let dest = resolve(d2)
        if dest != "%rax":
            s.add(mov("%rax", dest))
    return s

x86_64_darwin["IADD"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text") &
           mov(resolve(d0), "%rax") &
           "    add " & resolve(d1) & ", %rax\n"
    if d2 != "" and d2 != "00" and d2 != "0":
        let dest = resolve(d2)
        if dest != "%rax":
            s.add(mov("%rax", dest))
    return s

x86_64_darwin["ISUB"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text") &
           mov(resolve(d0), "%rax") &
           "    sub " & resolve(d1) & ", %rax\n"
    if d2 != "" and d2 != "00" and d2 != "0":
        let dest = resolve(d2)
        if dest != "%rax":
            s.add(mov("%rax", dest))
    return s

x86_64_darwin["IMUL"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text") &
           mov(resolve(d0), "%rax") &
           "    imul " & resolve(d1) & ", %rax\n"
    if d2 != "" and d2 != "00" and d2 != "0":
        let dest = resolve(d2)
        if dest != "%rax":
            s.add(mov("%rax", dest))
    return s

x86_64_darwin["IDIV"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text") &
           mov(resolve(d0), "%rax") &
           mov(resolve(d1), "%r11") &
           "    cqo\n" &
           "    idiv %r11\n"
    if d2 != "" and d2 != "00" and d2 != "0":
        let dest = resolve(d2)
        if dest != "%rax":
            s.add(mov("%rax", dest))
    return s

x86_64_darwin["INC"] = proc(d0, d1, d2: string): string =
    return setSection(".text") & "    addq $2, " & resolve(d0) & "\n"

x86_64_darwin["DEC"] = proc(d0, d1, d2: string): string =
    return setSection(".text") & "    subq $2, " & resolve(d0) & "\n"

# --- LOGIC & COMPARISON (Branchless!) ---
x86_64_darwin["LT"] = proc(d0: string, d1: string, d2: string): string =
    let dst = if d2 != "" and d2 != "00" and d2 != "0": resolve(d2) else: "%rax"
    return setSection(".text") & emitCmp(resolve(d0), resolve(d1)) & "    setl %al\n    movzbl %al, %eax\n    lea 1(%rax, %rax), %rax\n" & mov("%rax", dst)

x86_64_darwin["GT"] = proc(d0: string, d1: string, d2: string): string =
    let dst = if d2 != "" and d2 != "00" and d2 != "0": resolve(d2) else: "%rax"
    return setSection(".text") & emitCmp(resolve(d0), resolve(d1)) & "    setg %al\n    movzbl %al, %eax\n    lea 1(%rax, %rax), %rax\n" & mov("%rax", dst)

x86_64_darwin["EQ"] = proc(d0: string, d1: string, d2: string): string =
    let dst = if d2 != "" and d2 != "00" and d2 != "0": resolve(d2) else: "%rax"
    return setSection(".text") & emitCmp(resolve(d0), resolve(d1)) & "    sete %al\n    movzbl %al, %eax\n    lea 1(%rax, %rax), %rax\n" & mov("%rax", dst)

x86_64_darwin["JGE"] = proc(d0: string, d1: string, d2: string): string =
    let lbl = d2.replace("[", "").replace("]", "")
    return setSection(".text") & emitCmp(resolve(d0), resolve(d1)) & "    jge " & lbl & "\n"

x86_64_darwin["JLE"] = proc(d0: string, d1: string, d2: string): string =
    let lbl = d2.replace("[", "").replace("]", "")
    return setSection(".text") & emitCmp(resolve(d0), resolve(d1)) & "    jle " & lbl & "\n"

# --- Control Flow ---
x86_64_darwin["JMP"] = proc(d0: string, d1: string, d2: string): string =
    return setSection(".text") & "    jmp " & d0.replace("[", "").replace("]", "") & "\n"

x86_64_darwin["JNZ"] = proc(d0: string, d1: string, d2: string): string =
    var s = setSection(".text")
    s.add("    cmp $3, %rax\n")
    s.add("    je " & d0 & "\n")
    return s

x86_64_darwin["JEZ"] = proc(d0: string, d1: string, d2: string): string =
    return setSection(".text") & "    test %rax, %rax\n    jz " & d0.replace("[", "").replace("]", "") & "\n"

x86_64_darwin["JF"] = proc(d0, d1, d2: string): string =
    let r = resolve(d0)
    let lbl = d1.replace("[", "").replace("]", "")
    var s = setSection(".text")
    if isReg(r): s.add("    cmp $1, " & r & "\n")
    elif isMem(r): s.add("    cmpq $1, " & r & "\n")
    else: s.add(mov(r, "%rax") & "    cmp $1, %rax\n")
    s.add("    je " & lbl & "\n")
    return s

x86_64_darwin["CMP"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(mov(resolve(d0), "%rdi"))
    s.add(mov(resolve(d1), "%rsi"))
    s.add("    call _runtime_eq\n")
    if d2 != "" and d2 != "00":
         s.add("    mov %rax, " & resolve(d2) & "\n")
    return s

# --- IO & META ---
x86_64_darwin["WRITE"] = proc(d0: string, d1: string, d2: string): string =
    var arg = d0
    if arg.startsWith("[\"") and arg.endsWith("\"]"):
        let content = arg[2..^3].replace("\\n", "\\n")
        let lbl = "str_" & $rodata_counter
        rodata_counter.inc()
        return setSection(".rodata") & lbl & ":\n    .asciz \"" & content & "\"\n" &
               setSection(".text") & "    lea " & lbl & "(%rip), %rdi\n    call _print_string\n"

    return setSection(".text") & "    mov " & resolve(arg) & ", %rdi\n    call _print_int\n"

x86_64_darwin["EXIT"] = proc(d0: string, d1: string, d2: string): string =
    CURRENT_FUNC_NAME = ""
    currentFuncFrameAllocated = false
    var to_append = setSection(".text")
    to_append.add("    call F_main\n")
    if not generateObjectFile:
        to_append.add("    mov $0, %rdi\n")
        to_append.add("    call _exit_program\n")
    else:
        to_append.add("    mov $0, %rax\n")
        to_append.add("    leave\n")
        to_append.add("    ret\n")
    return to_append

x86_64_darwin["STR"] = proc(d0, d1, d2: string): string =
    var s = setSection(".rodata")
    let label = resolve(d0).replace("$", "")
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

x86_64_darwin["WRITES"] = proc(d0: string, d1: string, d2: string): string =
    var s = setSection(".text")
    s.add(mov(resolve(d0), "%rdi"))
    s.add("    call _print_string\n")
    return s

x86_64_darwin["READ"] = proc(d0: string, d1: string, d2: string): string =
    var s = setSection(".text")
    s.add("    call _read_string\n")
    s.add("    mov %rax, " & resolve(d0) & "\n")
    return s

# --- MAP / ARRAY OPERATIONS ---
x86_64_darwin["NEWMAP"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add("    call _new_map\n")
    s.add(mov("%rax", resolve(d0)))
    return s

x86_64_darwin["MSET"] = proc(d0: string, d1: string, d2: string): string =
    var s = setSection(".text")
    s.add(mov(resolve(d0), "%rdi"))
    s.add(mov(resolve(d1), "%rsi"))
    s.add(mov(resolve(d2), "%rdx"))
    s.add("    call _collection_set\n")
    return s

x86_64_darwin["MGET"] = proc(d0: string, d1: string, d2: string): string =
    var s = setSection(".text")
    s.add(mov(resolve(d1), "%rdi"))
    s.add(mov(resolve(d2), "%rsi"))
    s.add("    call _collection_get\n")
    s.add("    mov %rax, " & resolve(d0) & "\n")
    return s

x86_64_darwin["MLEN"] = proc(d0: string, d1: string, d2: string): string =
    var s = setSection(".text")
    s.add(mov(resolve(d1), "%rdi"))
    s.add("    call _collection_len\n")
    s.add("    mov %rax, " & resolve(d0) & "\n")
    return s

x86_64_darwin["MHEAD"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(mov(resolve(d1), "%rdi"))
    s.add("    call _map_head\n")
    s.add("    mov %rax, " & resolve(d0) & "\n")
    return s

x86_64_darwin["MKEY"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(mov(resolve(d1), "%rdi"))
    s.add("    call _node_key\n")
    s.add("    mov %rax, " & resolve(d0) & "\n")
    return s

x86_64_darwin["MVAL"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(mov(resolve(d1), "%rdi"))
    s.add("    call _node_val\n")
    s.add("    mov %rax, " & resolve(d0) & "\n")
    return s

x86_64_darwin["MNEXT"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(mov(resolve(d1), "%rdi"))
    s.add("    call _node_next\n")
    s.add("    mov %rax, " & resolve(d0) & "\n")
    return s

x86_64_darwin["DEL"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(mov(resolve(d0), "%rdi"))
    s.add(mov(resolve(d1), "%rsi"))
    s.add("    call _map_delete\n")
    return s

x86_64_darwin["NEWARR"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(mov(resolve(d1), "%rdi"))
    s.add("    call _new_array\n")
    s.add("    mov %rax, " & resolve(d0) & "\n")
    return s

# --- FILE I/O OPERATIONS ---
x86_64_darwin["FOPEN"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(mov(resolve(d1), "%rdi"))
    s.add(mov(resolve(d2), "%rsi"))
    s.add("    sar $1, %rsi\n")
    s.add("    mov $420, %rdx\n")
    s.add("    call _file_open\n")
    s.add("    shl $1, %rax\n")
    s.add("    or $1, %rax\n")
    s.add("    mov %rax, " & resolve(d0) & "\n")
    return s

x86_64_darwin["FWRITE"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(mov(resolve(d0), "%rdi"))
    s.add("    sar $1, %rdi\n")
    s.add(mov(resolve(d1), "%rsi"))
    s.add("    call _file_write\n")
    return s

x86_64_darwin["FREAD"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(mov(resolve(d1), "%rdi"))
    s.add("    sar $1, %rdi\n")
    s.add(mov(resolve(d2), "%rsi"))
    s.add("    sar $1, %rsi\n")
    s.add("    call _file_read\n")
    s.add("    mov %rax, " & resolve(d0) & "\n")
    return s

x86_64_darwin["READF"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(mov(resolve(d1), "%rdi"))
    s.add("    call _read_file\n")
    s.add("    mov %rax, " & resolve(d0) & "\n")
    return s

x86_64_darwin["FCLOSE"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(mov(resolve(d0), "%rdi"))
    s.add("    sar $1, %rdi\n")
    s.add("    call _file_close\n")
    return s

# --- ARGV ---
x86_64_darwin["ARGV"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    let lblSafe = getUniqueLabel("argv_safe")
    let lblDone = getUniqueLabel("argv_done")

    s.add(mov(resolve(d0), "%rax"))
    s.add("    sar $1, %rax\n")
    s.add("    cmp _argc(%rip), %rax\n")
    s.add("    jl " & lblSafe & "\n")
    s.add("    movq $1, " & resolve(d1) & "\n")
    s.add("    jmp " & lblDone & "\n")
    s.add(lblSafe & ":\n")
    s.add("    mov %rax, %rdi\n")
    s.add("    call _runtime_get_arg\n")
    s.add("    mov %rax, " & resolve(d1) & "\n")
    s.add(lblDone & ":\n")
    return s

x86_64_darwin["CAT"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(mov(resolve(d1), "%rdi"))
    s.add(mov(resolve(d2), "%rsi"))
    s.add("    call _string_concat\n")
    s.add("    mov %rax, " & resolve(d0) & "\n")
    return s

x86_64_darwin["TYPEOF"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(mov(resolve(d1), "%rdi"))
    s.add("    call _get_type_str\n")
    s.add("    mov %rax, " & resolve(d0) & "\n")
    return s

x86_64_darwin["MALLOC"] = proc(d0: string, d1: string, d2: string): string = return "    # [MALLOC]\n"
x86_64_darwin["FREE"] = proc(d0: string, d1: string, d2: string): string =
    var to_append = setSection(".text")
    to_append.add(mov(resolve(d0), "%rdi"))
    to_append.add("    call __free\n")
    return to_append

x86_64_darwin["COPY"] = proc(d0, d1, d2: string): string =
    return setSection(".text") & mov(resolve(d0), resolve(d1))

x86_64_darwin["ITS"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(mov(resolve(d1), "%rdi"))
    s.add("    call _runtime_to_string\n")
    s.add("    mov %rax, " & resolve(d0) & "\n")
    return s

x86_64_darwin["MOVSD"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add("    movsd " & d0 & "(%rip), %" & d1 & "\n")
    return s

x86_64_darwin["FSTORE"] = proc(d0, d1, d2: string): string =
    var s = setSection(".data")
    s.add(d0 & ": .double " & d1 & "\n")
    return s

# --- NETWORKING ---
x86_64_darwin["NET_SOCKET"] = proc(d0, d1, d2: string): string =
    return setSection(".text") & "    call _socket_create\n    mov %rax, " & resolve(d0) & "\n"

x86_64_darwin["NET_BIND"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(mov(resolve(d0), "%rdi"))
    s.add(mov(resolve(d1), "%rsi"))
    s.add("    call _socket_bind\n")
    return s

x86_64_darwin["NET_LISTEN"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(mov(resolve(d0), "%rdi"))
    s.add("    call _socket_listen\n")
    return s

x86_64_darwin["NET_ACCEPT"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(mov(resolve(d1), "%rdi"))
    s.add("    call _socket_accept\n")
    s.add("    mov %rax, " & resolve(d0) & "\n")
    return s

x86_64_darwin["NET_WRITE"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(mov(resolve(d0), "%rdi"))
    s.add(mov(resolve(d1), "%rsi"))
    s.add("    call _socket_write\n")
    return s

x86_64_darwin["NET_CLOSE"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(mov(resolve(d0), "%rdi"))
    s.add("    call _socket_close\n")
    return s

x86_64_darwin["NET_RECV"] = proc(d0, d1, d2: string): string =
    var s = setSection(".text")
    s.add(mov(resolve(d1), "%rdi"))
    s.add(mov(resolve(d2), "%rsi"))
    s.add("    call _socket_read\n")
    s.add("    mov %rax, " & resolve(d0) & "\n")
    return s

x86_64_darwin["NOP"] = proc(d0: string, d1: string, d2: string): string = return "    nop\n"
x86_64_darwin["__required"] = proc(d0: string, d1: string, d2: string): string = return ""
x86_64_darwin["__makeTemp"] = proc(d0: string, d1: string, d2: string): string = return ""
x86_64_darwin["__finalize"] = proc(d0: string, d1: string, d2: string): string = return ""
x86_64_darwin["__comment"] = proc(d0: string, d1: string, d2: string): string =
    DebugInformation.add("    " & d1 & ": " & d2)
    return "    # " & d0

x86_64_darwin["MOV"] = proc(d0, d1, d2: string): string =
    return setSection(".text") & mov(resolve(d1), resolve(d0))

x86_64_darwin["NSUB"] = proc(d0, d1, d2: string): string =
    if CURRENT_FUNC_NAME.len > 0 and currentFuncFrameAllocated:
        return ""
    return setSection(".text") & "    sub " & resolve(d0) & ", %rsp\n"

x86_64_darwin["NADD"] = proc(d0, d1, d2: string): string =
    return "    add " & resolve(d0) & ", %rsp\n"
