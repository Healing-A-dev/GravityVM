import strutils, tables, sets
import memory

type
  FuncFrameLayout* = object
    savedRegs*: seq[string]    # Subset of ["%rbx", "%r12", "%r13", "%r14", "%r15"] used
    savedVRegs*: seq[string]   # Matching subset of ["r9", "r10", "r11", "r12", "r13"]
    savedArmRegs*: seq[string] # Matching subset of ["x19", "x20", "x21", "x22", "x23"]
    baseOff*: int              # Aligned local stack area (above saved regs)
    totalFrame*: int           # Total stack reservation (locals + savedRegs, 16-byte aligned)

var FUNC_FRAME_INFO* = initTable[string, FuncFrameLayout]()
var FUNC_SKIP_LABELS* = initHashSet[string]()
var CURRENT_FUNC_NAME* = ""

proc canonicalCalleeReg(op: string): string =
  var clean = op.replace("!", "").replace("[", "").replace("]", "")
  case clean
  of "r9", "%rbx", "srb": return "%rbx"
  of "r10", "%r12": return "%r12"
  of "r11", "%r13": return "%r13"
  of "r12", "%r14": return "%r14"
  of "r13", "%r15": return "%r15"
  else: return ""

proc parseRbpOffset(op: string): int =
  if not op.contains("(%rbp)"): return 0
  var clean = op.replace("$", "").replace("!", "").replace("[", "").replace("]", "")
  let idx = clean.find("(%rbp)")
  if idx <= 0: return 0
  try:
    let off = parseInt(clean[0 ..< idx])
    if off < 0: return -off
  except: discard
  return 0

proc isR14OrR15(op: string): bool =
  let clean = op.replace("!", "").replace("[", "").replace("]", "")
  return clean == "r14" or clean == "r15"

proc isTempSlot(op: string): bool =
  return op.contains("(%rbp)") and not op.startsWith("$")

proc isDataOnlyOp(op: string): bool =
  return op in ["1E", "3B", "0H", "0I", "1H"]

proc analyzeFunctions*(instructions: seq[string]) =
  FUNC_FRAME_INFO.clear()
  FUNC_SKIP_LABELS.clear()
  CURRENT_FUNC_NAME = ""

  # Pre-collect skip labels: 0B [L_skip] followed by [optional 1H] + 0J [F_*]
  var scan = 0
  while scan + 7 < instructions.len:
    if instructions[scan] == "0B":
      let skipLbl = instructions[scan + 1].replace("[", "").replace("]", "")
      var nxt = scan + 4
      if nxt + 3 < instructions.len and instructions[nxt] == "1H":
        nxt.inc(4)
      if nxt + 3 < instructions.len and instructions[nxt] == "0J":
        let fnLbl = instructions[nxt + 1].replace("[", "").replace("]", "")
        if fnLbl.startsWith("F_"):
          FUNC_SKIP_LABELS.incl(skipLbl)
    scan.inc(4)

  var i = 0
  var inFunc = false
  var curFunc = ""
  var usedSet = initHashSet[string]()
  var maxLocal = 0
  var nsubVal = 0

  proc flushFunc() =
    if not inFunc or curFunc.len == 0: return
    var ordered: seq[string] = @[]
    var orderedV: seq[string] = @[]
    var orderedArm: seq[string] = @[]
    const regMap = [
      ("%rbx", "r9",  "x19"),
      ("%r12", "r10", "x20"),
      ("%r13", "r11", "x21"),
      ("%r14", "r12", "x22"),
      ("%r15", "r13", "x23")
    ]
    for entry in regMap:
      if entry[0] in usedSet:
        ordered.add(entry[0])
        orderedV.add(entry[1])
        orderedArm.add(entry[2])
    var base = max(maxLocal, nsubVal)
    if base > 0:
      base = (base + 15) and not 15
    var total = base + ordered.len * 8
    if total > 0:
      total = (total + 15) and not 15
    FUNC_FRAME_INFO[curFunc] = FuncFrameLayout(
      savedRegs: ordered,
      savedVRegs: orderedV,
      savedArmRegs: orderedArm,
      baseOff: base,
      totalFrame: total
    )

  while i + 3 < instructions.len:
    let op = instructions[i]
    let a0 = instructions[i + 1]
    let a1 = instructions[i + 2]
    let a2 = instructions[i + 3]

    if op == "0J":
      let lbl = a0.replace("[", "").replace("]", "")
      if lbl.startsWith("F_"):
        flushFunc()
        inFunc = true
        curFunc = lbl
        usedSet.clear()
        maxLocal = 0
        nsubVal = 0
      elif lbl == "ENTRY" or (lbl in FUNC_SKIP_LABELS):
        flushFunc()
        inFunc = false
        curFunc = ""
      i.inc(4)
      continue

    if inFunc:
      if op == "0L" or (op == "1A" and (a0 == "%rbp" or a0 == "rbp")):
        flushFunc()
        inFunc = false
        curFunc = ""
        i.inc(4)
        continue

      if op == "41": # NSUB
        try:
          let v = parseInt(a0.replace("$", ""))
          if v > nsubVal: nsubVal = v
        except: discard
      else:
        for operand in [a0, a1, a2]:
          let cr = canonicalCalleeReg(operand)
          if cr.len > 0: usedSet.incl(cr)
          let off = parseRbpOffset(operand)
          if off > maxLocal: maxLocal = off
          if isR14OrR15(operand) and maxLocal < 16: maxLocal = 16
    i.inc(4)

  flushFunc()

proc countOperandReadsRange(instructions: seq[string], startIdx, endIdx: int): Table[string, int] =
  result = initTable[string, int]()
  var i = startIdx
  while i + 3 < endIdx:
    let op = instructions[i]
    let a0 = instructions[i + 1]
    let a1 = instructions[i + 2]
    let a2 = instructions[i + 3]

    case op
    of "40", "0G": # dest=a0, src=a1
      result[a1] = result.getOrDefault(a1, 0) + 1
    of "0A": # COPY src=a0, dest=a1
      result[a0] = result.getOrDefault(a0, 0) + 1
    of "03": # STORE dest=a0, src=a1
      result[a1] = result.getOrDefault(a1, 0) + 1
    of "05", "06", "07", "08", "43", "44", "45", "46", "0M", "0N", "0D": # src=a0, a1; dest=a2
      result[a0] = result.getOrDefault(a0, 0) + 1
      result[a1] = result.getOrDefault(a1, 0) + 1
    of "1B": # CALL fn, argc, dest=a2
      discard
    of "1D", "20", "01", "50": # dest=a0
      discard
    of "22", "23", "24", "25", "26", "27", "30", "0O", "0T", "2D", "28", "2A", "2E", "53", "56": # dest=a0, src=a1, a2
      result[a1] = result.getOrDefault(a1, 0) + 1
      result[a2] = result.getOrDefault(a2, 0) + 1
    else:
      result[a0] = result.getOrDefault(a0, 0) + 1
      result[a1] = result.getOrDefault(a1, 0) + 1
      result[a2] = result.getOrDefault(a2, 0) + 1
    i.inc(4)

proc canonicalOpKey(op: string): string =
  let clean = op.replace("!", "").replace("[", "").replace("]", "")
  if clean in ["r0", "%rax", "sra"]: return "r0"
  return clean

proc instrReads(op, a0, a1, a2, key: string): bool =
  case op
  of "40", "0G":
    return canonicalOpKey(a1) == key
  of "0A":
    return canonicalOpKey(a0) == key
  of "03":
    return canonicalOpKey(a1) == key
  of "05", "06", "07", "08", "43", "44", "45", "46", "0M", "0N", "0D", "4A", "4B":
    return canonicalOpKey(a0) == key or canonicalOpKey(a1) == key
  of "1B": # CALL fn, argc, dest -> never reads r0 or stack slots directly (args pushed or in r1..r6)
    return false
  of "1D", "20", "01", "50":
    return false
  of "1C": # RET
    if a0 == "" or a0 == "0" or a0 == "00":
      return key == "r0"
    return canonicalOpKey(a0) == key
  of "0C", "0K", "0Q": # JNZ/JEZ read r0
    return key == "r0"
  of "22", "23", "24", "25", "26", "27", "30", "0O", "0T", "2D", "28", "2A", "2E", "53", "56":
    return canonicalOpKey(a1) == key or canonicalOpKey(a2) == key
  of "0J", "0B", "0L", "41", "42", "00", "1E", "3B", "1H", "0H", "0I":
    return false
  else:
    return canonicalOpKey(a0) == key or canonicalOpKey(a1) == key or canonicalOpKey(a2) == key

proc instrKills(op, a0, a1, a2, key: string): bool =
  case op
  of "40", "0G", "1D", "20", "01", "50", "22", "23", "24", "25", "26", "27", "30", "0O", "0T", "2D", "28", "2A", "2E", "53", "56":
    return canonicalOpKey(a0) == key
  of "03":
    return a0.contains("(%rbp)") and canonicalOpKey(a0) == key
  of "0A":
    return canonicalOpKey(a1) == key
  of "05", "06", "07", "08", "43", "44", "45", "46", "0M", "0N", "0D":
    let dest = if a2 == "" or a2 == "00" or a2 == "0": "r0" else: canonicalOpKey(a2)
    return dest == key
  of "1B":
    if key == "r0": return true
    if a2 != "" and a2 != "00" and a2 != "0" and canonicalOpKey(a2) == key: return true
    return false
  else:
    return false

proc isDeadFrom(prog: seq[string], startIdx, endIdx, pos: int, labelPos: Table[string, int], key: string, depth: int = 0): bool =
  var p = pos
  var steps = 0
  while p + 3 < endIdx and steps < 32:
    let op = prog[p]
    let a0 = prog[p + 1]
    let a1 = prog[p + 2]
    let a2 = prog[p + 3]
    if instrReads(op, a0, a1, a2, key):
      return false
    if op == "1C" or op == "0L":
      return true
    if instrKills(op, a0, a1, a2, key):
      return true
    if op == "0B": # Follow unconditional jump
      if depth < 2:
        let lbl = a0.replace("[", "").replace("]", "")
        if labelPos.hasKey(lbl):
          return isDeadFrom(prog, startIdx, endIdx, labelPos[lbl], labelPos, key, depth + 1)
      return false
    if op in ["0P", "4A", "4B", "0C", "0K", "0Q"]:
      # Branch: only dead if dead on BOTH paths (bounded depth)
      if depth < 1:
        let lbl = (if op == "0P": a1 elif op in ["4A", "4B"]: a2 else: a0).replace("[", "").replace("]", "")
        if labelPos.hasKey(lbl):
          return isDeadFrom(prog, startIdx, endIdx, p + 4, labelPos, key, depth + 1) and
                 isDeadFrom(prog, startIdx, endIdx, labelPos[lbl], labelPos, key, depth + 1)
      return false
    p.inc(4)
    inc steps
  return false

proc optimizeRange(prog: seq[string], startIdx, endIdx: int, enableBranchFusion: bool): seq[string] =
  let reads = countOperandReadsRange(prog, startIdx, endIdx)
  var labelPos = initTable[string, int]()
  var scan = startIdx
  while scan + 3 < endIdx:
    if prog[scan] == "0J":
      let lbl = prog[scan + 1].replace("[", "").replace("]", "")
      labelPos[lbl] = scan + 4
    scan.inc(4)

  result = newSeqOfCap[string](endIdx - startIdx)
  var i = startIdx
  while i + 3 < endIdx:
    let op = prog[i]
    let a0 = prog[i + 1]
    let a1 = prog[i + 2]
    let a2 = prog[i + 3]

    # 1. Self-move elimination: MOV X, X / UPD X, X / COPY X, X
    if (op == "40" or op == "0G" or op == "0A") and a0 == a1:
      i.inc(4)
      continue

    let hasNext = (i + 7 < endIdx)
    let op1 = if hasNext: prog[i + 4] else: ""
    let b0  = if hasNext: prog[i + 5] else: ""
    let b1  = if hasNext: prog[i + 6] else: ""
    let b2  = if hasNext: prog[i + 7] else: ""

    # 2. Fallthrough jump elimination: JMP [L] immediately before LBL [L]
    if hasNext and op == "0B" and op1 == "0J":
      let jmpLbl = a0.replace("[", "").replace("]", "")
      let defLbl = b0.replace("[", "").replace("]", "")
      if jmpLbl == defLbl:
        i.inc(4)
        continue

    # 3. Redundant zero-before-overwrite: STORE slot, 0 followed by direct write to same slot
    if hasNext and op == "03" and a1 == "0" and a0.contains("(%rbp)"):
      if op1 in ["40", "0G", "1D", "20", "2D", "0T", "28", "2A", "2E", "0O"] and b0 == a0:
        if b1 != a0 and b2 != a0:
          i.inc(4)
          continue

    # 4. Compare-and-branch fusion (native targets):
    #    LT a, b, tmp; JF tmp, L  ->  4A (JGE) a, b, L
    #    GT a, b, tmp; JF tmp, L  ->  4B (JLE) a, b, L
    if enableBranchFusion and hasNext and (op == "0M" or op == "0N") and op1 == "0P":
      let dest = if a2 == "" or a2 == "00" or a2 == "0": "r0" else: a2
      let destKey = canonicalOpKey(dest)
      if canonicalOpKey(b0) == destKey:
        let tgtLbl = b1.replace("[", "").replace("]", "")
        let isSingleRead = (destKey != "r0" and reads.getOrDefault(dest, 0) <= 1)
        let isLocallyDead = labelPos.hasKey(tgtLbl) and
                            isDeadFrom(prog, startIdx, endIdx, i + 8, labelPos, destKey) and
                            isDeadFrom(prog, startIdx, endIdx, labelPos[tgtLbl], labelPos, destKey)
        if isSingleRead or isLocallyDead:
          let fusedOp = if op == "0M": "4A" else: "4B"
          result.add(fusedOp)
          result.add(a0)
          result.add(a1)
          result.add(b1)
          i.inc(8)
          continue

    # 5. Result forwarding for 3-address ops & CALL:
    #    OP a, b, tmp; MOV/UPD dest, tmp  ->  OP a, b, dest (when tmp is dead afterwards)
    if hasNext and op in ["05", "06", "07", "08", "43", "44", "45", "46", "0M", "0N", "1B"] and
       (op1 == "40" or op1 == "0G") and a2 == b1 and a2 != "00" and a2 != "" and
       (isTempSlot(a2) or canonicalOpKey(a2) == "r0"):
      let k = canonicalOpKey(a2)
      let tmpDead = (isTempSlot(a2) and reads.getOrDefault(a2, 0) == 1) or
                    isDeadFrom(prog, startIdx, endIdx, i + 8, labelPos, k)
      if tmpDead:
        result.add(op)
        result.add(a0)
        result.add(a1)
        result.add(b0)
        i.inc(8)
        continue

    # 6. Temp-bounce PUSH folding:
    #    MOV/UPD tmp, val; PUSH tmp  ->  PUSH val (when tmp is dead afterwards)
    if hasNext and (op == "40" or op == "0G") and op1 == "1A" and
       b0 == a0 and (isTempSlot(a0) or canonicalOpKey(a0) == "r0"):
      let k = canonicalOpKey(a0)
      let tmpDead = (isTempSlot(a0) and reads.getOrDefault(a0, 0) == 1) or
                    isDeadFrom(prog, startIdx, endIdx, i + 8, labelPos, k)
      if tmpDead:
        result.add("1A")
        result.add(a1)
        result.add("00")
        result.add("00")
        i.inc(8)
        continue

    # 7. Return value folding:
    #    MOV/UPD r0/[sra], val; RET 00  ->  RET val
    if hasNext and (op == "40" or op == "0G") and op1 == "1C" and
       (a0 == "r0" or a0 == "[sra]" or a0 == "%rax") and (b0 == "00" or b0 == "0" or b0 == ""):
      result.add("1C")
      result.add(a1)
      result.add("00")
      result.add("00")
      i.inc(8)
      continue

    # 8. Dead consecutive MOV/UPD to same dest:
    if hasNext and (op == "40" or op == "0G") and (op1 == "40" or op1 == "0G") and
       a0 == b0 and b1 != a0 and not b1.contains(a0):
      i.inc(4)
      continue

    result.add(op)
    result.add(a0)
    result.add(a1)
    result.add(a2)

    # 9. Drop unreachable executable instructions after unconditional JMP / RET until next LBL/data
    if op == "0B" or op == "1C":
      i.inc(4)
      while i + 3 < endIdx:
        let nextOp = prog[i]
        if nextOp == "0J" or isDataOnlyOp(nextOp) or
           (nextOp == "03" and (prog[i+1].startsWith("@") or prog[i+1].startsWith("%") or (prog[i+1].startsWith("$") and not prog[i+1].contains("(%rbp)")))):
          break
        i.inc(4)
      continue

    i.inc(4)

proc optimizeBytecode*(instructions: seq[string], enableBranchFusion: bool = true): seq[string] =
  var prog = instructions
  for pass in 0 ..< 2:
    # Partition into per-function slices at 0J [F_*] boundaries so single-use temp counts are exact!
    var boundaries: seq[int] = @[0]
    var i = 0
    while i + 3 < prog.len:
      if prog[i] == "0J":
        let lbl = prog[i + 1].replace("[", "").replace("]", "")
        if lbl.startsWith("F_") or lbl == "ENTRY":
          if i > boundaries[^1]:
            boundaries.add(i)
      i.inc(4)
    if boundaries[^1] < prog.len:
      boundaries.add(prog.len)

    var outProg = newSeqOfCap[string](prog.len)
    for b in 0 ..< boundaries.len - 1:
      let sliceOpt = optimizeRange(prog, boundaries[b], boundaries[b + 1], enableBranchFusion)
      for s in sliceOpt:
        outProg.add(s)
    prog = outProg
  return prog

proc optimizeAsmLines*(textChunks: seq[string]): seq[string] =
  var lines: seq[string] = @[]
  for chunk in textChunks:
    if chunk.len == 0: continue
    for line in chunk.splitLines():
      if line.len > 0:
        lines.add(line)

  var res = newSeqOfCap[string](lines.len)
  var i = 0
  while i < lines.len:
    let cur = lines[i]
    let t = cur.strip()

    if t.startsWith("mov ") or t.startsWith("movq "):
      let sp = t.find(' ')
      let body = t[sp + 1 .. ^1]
      let comma = body.find(", ")
      if comma > 0:
        let src = body[0 ..< comma].strip()
        let dst = body[comma + 2 .. ^1].strip()
        if src == dst:
          i.inc()
          continue

        if i + 1 < lines.len and src.startsWith("%") and dst.contains("(%rbp)"):
          let nxt = lines[i + 1].strip()
          if nxt.startsWith("mov "):
            let nbody = nxt[4 .. ^1]
            let ncomma = nbody.find(", ")
            if ncomma > 0:
              let nsrc = nbody[0 ..< ncomma].strip()
              let ndst = nbody[ncomma + 2 .. ^1].strip()
              if nsrc == dst:
                res.add(cur)
                if ndst == src:
                  i.inc(2)
                  continue
                elif ndst.startsWith("%"):
                  res.add("    mov " & src & ", " & ndst)
                  i.inc(2)
                  continue

        if i + 1 < lines.len and src.startsWith("%") and dst.startsWith("%"):
          let nxt = lines[i + 1].strip()
          if nxt.startsWith("mov "):
            let nbody = nxt[4 .. ^1]
            let ncomma = nbody.find(", ")
            if ncomma > 0:
              let nsrc = nbody[0 ..< ncomma].strip()
              let ndst = nbody[ncomma + 2 .. ^1].strip()
              if nsrc == dst and ndst == src:
                res.add(cur)
                i.inc(2)
                continue

    res.add(cur)
    i.inc()

  return @[res.join("\n") & "\n"]
