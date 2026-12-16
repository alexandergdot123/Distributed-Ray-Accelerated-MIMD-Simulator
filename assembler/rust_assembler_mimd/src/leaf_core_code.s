.org 0x2C //TODO

    beq r15, r15, download_bvh_tree, true

    RAY_QUEUE_HIGH: 
    .data -1
    RAY_QUEUE_LOW: 
    .data -1
    IS_BRANCH_CORE: 
    .data -1
    ROOT_NODE_ID:           
    .data -1
    NODE_INDEX_OF_ROOT:
    .data -1
    beq r15, r15, download_bvh_tree, true   # AI [183b]: KEEP. Entry point: the bootloader jumps to 0x44 (START_OF_DOWNLOADING_MORE_CODE), not 0x2C. [183] removed it (X1 crashed at 74,575: core ran into the next code and yielded holding getowner)

#LEAF CORE MAIN LOOP START

START_RAY_TRAVERSAL:
    lw r1, ROOT_NODE_ADDRESS         # r1 = node
START_SEARCHING:
    # AI [SL] stackless traversal (STACKLESS_TRAVERSAL_PLAN.md): ray byte 62 = entry direction into node r1:
    #   0 = from the parent (test this node), 1 = back from the left child (go right), 2 = back from the right child (go up).
    #   Words 44 and 48 (old visited bitfields) are no longer used.
    yield r8                         # clobber r8
    lbu r2, r0, 62                    # r2 = entry direction (byte 62, was the depth byte)
    and r7, r7, 0
    beq r2, r7, SL_TEST, true        # from the parent: test this node
    add r3, r7, 1
    bne r2, r3, SL_ASCEND, true      # from the right child: both subtrees done, go up
    sb r7, r0, 62                    # from the left child: enter the right child from its parent
    lhu r1, r1, 26                   # r1 = node->right_child
    beq r15, r15, START_SEARCHING, true
SL_ASCEND:                           # leave node r1 upward (miss, leaf done, or both children done). Clobbers r6-r8.
    lbu r6, r1, 30                   # r6 = node->is_right
    add r6, r6, 1                    # 1 = back from the left child, 2 = back from the right child
    sb r6, r0, 62
    lhu r6, r1, 28                   # r6 = node->parent
    and r7, r7, 0
    or r8, r7, 0xFFFF
    srl r8, r8, 16                   # r8 = 0x0000FFFF
    beq r6, r8, SEND_RAY_UP, false  # top of my copy of the tree: hand the ray to its owner (r1 = top node, r7 = 0)   AI [285] (Alex): hint true -> false (taken 8.0% of 87145714, Y36 6-18M)
    add r1, r6, 0
    beq r15, r15, START_SEARCHING, true
SL_TEST:
    jmp r8, AABB_INTERSECT           # r0 = ray, r1 = node, r7 = 0

#UNCONDITIONAL BRANCH

AABB_INTERSECT_RETURN: #r11 = 1 (hit), 0 (miss), r7 = 0
    # if (hit)
    bne r11, r7, AABB_MISS, false  # AI [228]: AABB_INTERSECT now returns r11 = 1 on miss (see AABB_INTERSECT)   AI [285] (Alex): hint true -> false (taken 48.0% of 82339318, Y36 6-18M)

    # if result == hit)
    # if (node->tri_count == 0) <- ASSUME RAY -> TRI_INDEX
    lbu r6, r1, 31                      #r6 = node->tri_count   
    bne r6, r7, IS_LEAF_NODE, false  # if (node->tri_count != 0) then IS_LEAF_NODE   AI [285] (Alex): hint true -> false (taken 15.2% of 42836986, Y36 6-18M)

# if (node->tri_count == 0)
IS_INTERNAL_NODE:

    # if (node->node_id != 0xFFFF)
    lw r6, r1, 44                          # r6 = node->node_id 
    or r9, r9, 0xFFFF                      # r9 = 0xFFFFFFFF
    beq r6, r9, TRAVERSE_OWN_CHILD, true   # if node->node_id == 0xFFFFFFFF then TRAVERSE_OWN_CHILD
    # owner == 0xFFFF means we own it

    lw r7, ROOT_NODE_ID                    # r7 = root_node_id (value)
    beq r6, r7, TRAVERSE_OWN_CHILD, true   # if node->node_id == root_node_id then TRAVERSE_OWN_CHILD
    and r7, r7, 0                          # r7 = 0

    # if node->node_id != root_node_id AND if node->node_id != 0xFFFFFFFF
    # AI fix: core_owner == 0xFFFF -> REJECT_PATH check moved below SEND_RAY_UP setup

# if core_owner != 0x0000FFFF:
SEND_RAY_UP:

    # standalone slot sentinel init
    # slot = 0xFFFFFFFF  //NEEDS FIX HERE! confirm r4 vs r13 as slot register
    and r4, r4, 0
    add r4, r4, -1
    # uint32_t sent = 0;
    and r3, r3, 0                   # r3 = sent = 0
    # AI fix: unknown owner -> spill to the node's DRAM queue (was checked before this setup, and SEND_RAY_UP sent to core 0xFFFF)
    lhu r9, r1, 34                  # r9 = node->core_owner
    or r11, r7, 0xFFFF              # r11 = 0xFFFFFFFF (r7 = 0)
    srl r11, r11, 16                # r11 = 0x0000FFFF
    beq r9, r11, REJECT_PATH, false
    srl r11, r15, 4                 # AI [154] (Alex): r11 = my core id. A stale cached owner equal to this core (copied by a NoC clone
    beq r9, r11, REJECT_PATH, false #   from its donor) would make the router panic on a self-addressed request: take the DRAM path instead

    # disable_interrupts(32)  -- leaf core uses only mailbox 32 for interrupts
    lw r6, r1, 44                  # r6 = node->node_id
    srl r11, r6, 13                 # AI fix [116] (Alex): a leaf sends to a branch core's mailbox 33 (receiver side), to a leaf's 32.
    and r11, r11, 1                 #   Imported branch stubs carry node_id + 8192, so bit 13 marks a branch target. Was always 32,
    add r11, r11, 32                #   so branch cores got every leaf request on 32.
    sll r6, r6, 17
    or r6, r6, r15                # r12 = request_word
    and r3, r3, 0

    # send_packet(request_word, node->core_owner, 32 or 33);
#AI[379]    lhu r9, r1, 34                  # r6 = node->core_owner
    or r9, r9, 0                    # AI [379] (Alex): no re-read of node->core_owner: send to the owner checked above (r9 untouched since). With 2 lanes another context could write 0xFFFF (NO_OWNER) in between and this sent to core 0xFFFF (Y66b crash 28.74M). Filler keeps every address.
    sll r12, r9, 6                  # AI [116]: core << 6 | pipe (r9 stays the owner for the SENDWAIT dump)
    or r11, r12, r11
    sendflit r6, r11
send_ray_loop:
#AI[384] switchctx 16                    # AI [377] (Alex): sleep 16 cycles (reply poll: kept short)
    switchctx 64                         # AI [384] (Alex: only N changes): reply poll 64 (was 16): fewer polls per forwarded ray
    # uint32_t msg_available = nb_recv(self.thread_id + 16);
    and r10, r15, 0xF               # r10 = thread_id
    add r11, r10, 16                # r11 = thread_id + 16 (shallow mailbox)
    nonblock r12, r11               # r12 = msg_available
    beq r12, r7, CHECK_DATA_MAILBOX, true   # r7=0, nothing on shallow mailbox

    # uint32_t msg = blocking_receive(self.thread_id + 16);
    block r12, r11                  # r12 = msg
    srl r13, r12, 31                # AI [113]: a late NoC-clone handshake word (bit 31) in my response mailbox: skip it
    bne r13, r7, CHECK_DATA_MAILBOX, false  # AI [285] (Alex): hint true -> false (taken 0.0% of 7820921, Y36 6-18M)

    # uint32_t header = msg >> 24;
    srl r13, r12, 24                # r13 = header

    # if (header == ack_ray)  -- ack_ray = 5
    add r11, r7, 5                 # r11 = 5 (ack_ray)
    bne r13, r11, REJECT_PATH, false  # AI [285] (Alex): hint true -> false (taken 0.8% of 7820920, Y36 6-18M)

    # ACK path: for (i = 0; i < 16; i++) send_packet(ray[i], core_owner, mailbox)
    srl r9, r12, 4
    sll r9, r9, 19
    srl r9, r9, 13    
    and r11, r12, 0xF               # r11 = dest mailbox from ack msg low nibble
    or r9, r9, r11                  # r13 = ray base ptr

    lw r7, r0, 0
    sendflit r7, r9
    lw r7, r0, 4
    sendflit r7, r9
    lw r7, r0, 8
    sendflit r7, r9
    lw r7, r0, 12
    sendflit r7, r9
    lw r7, r0, 16
    sendflit r7, r9
    lw r7, r0, 20
    sendflit r7, r9
    lw r7, r0, 24
    sendflit r7, r9
    lw r7, r0, 28
    sendflit r7, r9
    lw r7, r0, 32
    sendflit r7, r9
    lw r7, r0, 36
    sendflit r7, r9
    lw r7, r0, 40                   # AI fix: send word 40 as-is (marker | node_id); was LEAF_CORE_INDEX_FOR_BRANCH (positional, mismatched branch DFS order)
    sendflit r7, r9
    lw r7, r0, 44
    sendflit r7, r9
    lw r7, r0, 48
    sendflit r7, r9
    lw r7, r0, 52
    sendflit r7, r9
    lw r7, r0, 56
    sendflit r7, r9
    lw r7, r0, 60   
    sendflit r7, r9

    and r7, r7, 0                   # AI fix: r7 held ray word 60 here, so active_ray was not cleared and every later `beq ..., r7` zero test in the send loop misfired
    sb r7, r0, 63                   # ray->active_ray = 0  (r7=0)
    and r3, r3, 0
    add r3, r3, 1                   # r3 = sent = 1
    beq r15, r15, CHECK_DATA_MAILBOX, true

#UNCONDITIONAL BRANCH

REJECT_PATH:
    # push ray to DRAM queue
    lhu r8, r1, 40                  # r8 = node->queue_high_bit_addr
    setmembits r8                   # set address bits to reach node's DRAM stack
    lw r9, r1, 36                   # r9 = node->queue_low_bit_addr
    # AI [178] (Alex): per-slot sequence ring, see branch REJECT_PATH. No reservation counter.
    add r9, r9, 4                   # r9 = &tail
    atomadd_d r8, r9, 64            # r8 = t = old tail (r8 is free after setmembits)
    and r10, r10, 0                 # AI [244] (Alex): rule 2: count my contexts inside a push
    add r10, r10, PUSH_WAIT
    atomadd r10, r10, 1
    and r10, r8, 0x3FFF             # r10 = t & 0x3FFF (ring mask)
    add r9, r9, 16224               # r9 = queue base + 16228 (start of ray slots)
    add r9, r9, r10                 # r9 = slot = slots + (t & mask)

WAIT_FOR_SLOT_TO_OPEN:
    lw_d r10, r9, 44                # r10 = slot.seq (word 11, the ray's unused check_left)
    beq r10, r8, RAY_DRAM_WRITE_LOOP, false  # seq == t: the slot is free for this lap   AI [285] (Alex): hint true -> false (taken 12.9% of 1652893, Y36 6-18M)
    jmp r13, RELAX                  # AI [178] (Alex): relax() = 3 switchctx between far re-reads
    beq r15, r15, WAIT_FOR_SLOT_TO_OPEN, true
RAY_DRAM_WRITE_LOOP:
    lw r10, r0, 0                  # r10 = ray word i
    sw_d r10, r9, 0                # write to DRAM slot
    lw r10, r0, 4                  # r10 = ray word i
    sw_d r10, r9, 4                # write to DRAM slot
    lw r10, r0, 8                  # r10 = ray word i
    sw_d r10, r9, 8                # write to DRAM slot
    lw r10, r0, 12                  # r10 = ray word i
    sw_d r10, r9, 12                # write to DRAM slot
    lw r10, r0, 16                  # r10 = ray word i
    sw_d r10, r9, 16                # write to DRAM slot
    lw r10, r0, 20                  # r10 = ray word i
    sw_d r10, r9, 20                # write to DRAM slot
    lw r10, r0, 24                  # r10 = ray word i
    sw_d r10, r9, 24                # write to DRAM slot
    lw r10, r0, 28                  # r10 = ray word i
    sw_d r10, r9, 28                # write to DRAM slot
    lw r10, r0, 32                  # r10 = ray word i
    sw_d r10, r9, 32                # write to DRAM slot
    lw r10, r0, 36                  # r10 = ray word i
    sw_d r10, r9, 36                # write to DRAM slot
    lw r10, r0, 40                  # r10 = ray word i
    sw_d r10, r9, 40                # write to DRAM slot
                                    # AI [178]: word 44 is the slot's seq: not written with ray data
    lw r10, r0, 48                  # r10 = ray word i
    sw_d r10, r9, 48                # write to DRAM slot
    lw r10, r0, 52                  # r10 = ray word i
    sw_d r10, r9, 52                # write to DRAM slot
    lw r10, r0, 56                  # r10 = ray word i
    sw_d r10, r9, 56                # write to DRAM slot
    lw r10, r0, 60                  # r10 = ray word i
    sw_d r10, r9, 60                # write to DRAM slot
    and r14, r14, 0
    sb r14, r0, 63

    add r8, r8, 1                   # AI [178] (Alex): publish: store seq = t + 1
    sw_d r8, r9, 44                 #   (after the 15 stores, same target: in order)
    lw r9, r1, 36                   # r9 = queue_low_bit_addr (reload)
    add r9, r9, 8                   # AI [178]: r9 = &count
    atomadd_d r15, r9, 1            # announce: count++ (count = published rays not yet claimed)
    add r10, r14, PUSH_WAIT         # AI [244]: published: this context leaves the push (r14 = 0)
    atomadd r10, r10, -1
    add r9, r9, 12                  # r9 = &lock field (offset 20 from queue base)

ENSURE_NO_WRITERS:                  # AI [221] (Alex): no reader lock any more (see branch ENSURE_NO_WRITERS)

    lw r11, r1, 44                  # AI [140] (Alex): an imported branch stub (node_id + 8192, bit 13) points at the branch's receiver
    srl r11, r11, 13                #   queue, whose header has no owner list (the owners live in the main queue header, 32612 bytes
    beq r11, r7, OWNER_LIST_OK, true #   below). Reading the receiver header gave owner_count 0 -> NO_OWNER -> core_owner = 0xFFFF on
    add r9, r9, -32612              #   every push, so a leaf never learned a branch owner and every leaf->branch ray skipped the NoC.
OWNER_LIST_OK:                      #   r9 is only used to read the owner list below; the lock release reloads the queue address.
    lw_d r10, r9, 4                 # r10 = core_owner_count
    beq r10, r7, NO_OWNER, true     # r7=0, no owners

    # pick owner round-robin: idx = (core_id ^ clock) % core_owner_count
    getclk r11                      # r11 = clock
    srl r12, r15, 4                 # r12 = core_id
    #Adjusted because self was selected, so now cannot pick self
    xor r13, r12, r11               # r12 = core_id ^ clock = raw idx
    lhu r11, r1, 42                 # r13 = node->prev_index
    bne r13, r11, SKIP_BUMP, true    # if idx == prev_idx, bump to avoid repeat
BUMP_IDX:
    add r13, r13, 1                 # r12 = idx + 1
SKIP_BUMP:
    mod r13, r13, r10               # r12 = idx % core_owner_count
    sh r13, r1, 42                  # node->prev_index = idx
    sll r13, r13, 1                 # r12 = idx * 2 (uint16 slots)
    add r9, r9, r13                 # r9 = &core_slots[idx]
    lh_d r11, r9, 8                # r10 = core_to_cache (core_slots at +28 from lock field)
    srl r10, r11, 13                # AI [221] (Alex): only a core id 0..8191 is a valid pick (see branch)
    bne r10, r7, NO_OWNER, false  # (r7 = 0, r10 is reloaded in NO_OWNER)   AI [285] (Alex): hint true -> false (taken 0.0% of 72725, Y36 6-18M)
    beq r11, r12, NO_OWNER, false  # AI [285] (Alex): hint true -> false (taken 0.0% of 72725, Y36 6-18M)
    sh r11, r1, 34                  # node->core_owner = core_to_cache
    beq r15, r15, SKIP_EMERGENCY_ENQUEUE, true

NO_OWNER:
    and r11, r11, 0
    add r11, r11, 0xFFFF            # r11 = 0xFFFF
    sh r11, r1, 34                  # node->core_owner = 0xFFFF
    lw r9, r1, 36                   # AI [95] emergency-queue producer (re-enabled). r9 = queue base (membits are still this queue's)
    lw_d r10, r9, 24                # owner_count
    bne r10, r7, SKIP_EMERGENCY_ENQUEUE, false  # owners exist (self-pick fallback): nothing to do   AI [285] (Alex): hint true -> false (taken 0.0% of 140031, Y36 6-18M)
    lw r11, r1, 44                  # AI [234] (Alex): a ray that lands in an OWNERLESS queue leaves the in-flight count (-1); the core
    srl r11, r11, 13                #   that later takes the queue over adds its waiting rays back (leaf CLONE_REG). Stranded rays no
    bne r11, r7, NO_OWNER_NOSUB, false  # longer use up the 150K budget. Not for an imported branch stub (node_id + 8192): its receiver   AI [285] (Alex): hint true -> false (taken 0.0% of 140027, Y36 6-18M)
    lw r11, RAYS_IN_FLIGHT_HIGH     #   header has no owner list, so the 0 owners read above is not real (r7 = 0 here)
    setmembits r11
    lw r11, RAYS_IN_FLIGHT_LOW
    atomadd_d r15, r11, -1
    lhu r11, r1, 40                 # back to this queue's membits (r9 = queue base is read again below)
    setmembits r11
NO_OWNER_NOSUB:
    lw_d r10, r9, 8                 # rays waiting (count at +8; the branch read -12 = the lock field's -12, wrong after the reload)
    lw r11, EMERG_MIN_RAYS
    blte r10, r11, SKIP_EMERGENCY_ENQUEUE, true
    lw r11, r1, 44                  # AI fix [118]: no emergency for an imported branch stub (node_id + 8192). Its queue address is the
    srl r11, r11, 13                #   branch's receiver queue, whose header has no owner list (owners live in the main queue header),
    bne r11, r7, SKIP_EMERGENCY_ENQUEUE, false  # so owner_count read 0 every time, and q = node_id + 8192 indexed past the template table:   AI [285] (Alex): hint true -> false (taken 0.0% of 25461, Y36 6-18M)
                                    #   donors booted an all-zero entry (leaf firmware, node 0) and looped forever in FIND_BRANCH_NODE
                                    #   holding getowner (run 86: 358 frozen cores, run 84 ~470).
    lw r9, EMERGENCY_QUEUE_HIGH     # stack 0: emergency queue and the per-queue flag table
    setmembits r9
    lw r11, r1, 44                  # q = node->node_id (queue index)
    sll r11, r11, 2
    lw r12, EMERG_FLAG_LOW
    add r12, r12, r11               # &flag[q] (was queue+16924, inside the ray slots)
    atomadd_d r10, r12, 1
    bne r10, r7, EMERG_DONE, true   # already queued, or a core is on its way
    lw r9, EMERGENCY_QUEUE_LOW      # AI [179] (Alex): emergency queue as a per-slot sequence ring (as [178]). Entry = {q u16 at +0,
    add r9, r9, 4                   #   seq u16 at +2} (was valid u8 at +2): seq counts entries, s = t / 4 mod 2^16; 8192 entries.
    atomadd_d r10, r9, 4            # t = old tail (bytes); no reservation on count
    srl r12, r10, 2                 # s = t / 4 (r12 = &flag is no longer needed)
    sll r12, r12, 16
    srl r12, r12, 16                # s mod 2^16
    and r10, r10, 0x7FFF            # AI [162]: 8192 slots x 4 bytes (was 64)
    add r9, r9, r10
    add r9, r9, 8                   # slots start at base+12 (was base+8 = the count field)
EMERG_SLOT_WAIT:
    lhu_d r11, r9, 2                # seq
    beq r11, r12, EMERG_SLOT_MINE, true
    jmp r13, RELAX                  # AI [179]: relax() = 3 switchctx
    beq r15, r15, EMERG_SLOT_WAIT, true
EMERG_SLOT_MINE:
    lw r11, r1, 44                  # q
    sll r11, r11, 16                # AI [179]: q to 16 bits (the old sh_d stored only the low half; now it shares a word with seq)
    srl r11, r11, 16
    add r12, r12, 1                 # AI [179] (Alex): publish with a plain store of the whole entry: {q, seq = s + 1}
    sll r12, r12, 16                #   (s + 1 = 2^16 wraps to 0 here, same as the 16-bit seq)
    or r12, r12, r11
    sw_d r12, r9, 0                 # slot = q | (s + 1) << 16
    lw r9, EMERGENCY_QUEUE_LOW
    add r9, r9, 8
    atomadd_d r15, r9, 1            # announce: count++
EMERG_DONE:
    lhu r9, r1, 40                  # restore this queue's membits for the lock release below
    setmembits r9

SKIP_EMERGENCY_ENQUEUE:
    sb r7, r0, 63                   # ray->active_ray = 0  (r7=0)
    and r3, r3, 0
    add r3, r3, 1                   # r3 = sent = 1
CHECK_DATA_MAILBOX:
    and r10, r15, 0xF               # r10 = thread_id
    #add r10, r10, 16
    nonblock r12, r10               # r12 = nb_recv(thread_id) -- data mailbox
    and r7, r7, 0
    beq r12, r7, CHECK_INTERRUPT_MAILBOX, true   # r7=0, nothing available.
    block r11, r10
    sw r11, r4, 0
    block r11, r10
    sw r11, r4, 4
    block r11, r10
    sw r11, r4, 8
    block r11, r10
    sw r11, r4, 12
    block r11, r10
    sw r11, r4, 16
    block r11, r10
    sw r11, r4, 20
    block r11, r10
    sw r11, r4, 24
    block r11, r10
    sw r11, r4, 28
    block r11, r10
    sw r11, r4, 32
    block r11, r10
    sw r11, r4, 36
    block r11, r10
    sw r11, r4, 40
    block r11, r10
    sw r11, r4, 44
    block r11, r10
    sw r11, r4, 48
    block r11, r10
    sw r11, r4, 52
    block r11, r10
    sw r11, r4, 56
    block r11, r10
    sw r11, r4, 60
    add r11, r7, 1
    sb r11, r4, 63
    lw r1, ROOT_NODE_ADDRESS
    and r4, r4, 0
    add r4, r4, -1
CHECK_INTERRUPT_MAILBOX:
    beq r15, r15, SKIP_INTERRUPT_MAILBOX, true   # AI [146] (Alex): a sending context no longer polls 32 (it rejected every request it took).
                                    #   Context 15 (IRQ_CTX) and yielding workers serve 32/33 through EAT_RAY_INTERRUPT, so two contexts can both send.
 
#UNCONDITIONAL JMP

SKIP_INTERRUPT_MAILBOX:
    or r12, r12, 0xFFFF
    bne r12, r4, send_ray_loop, false
    beq r3, r7, send_ray_loop, true  # AI [285] (Alex): hint false -> true (taken 76.1% of 33412055, Y36 6-18M)
    intena 32
    beq r15, r15, ray_done, true
TRAVERSE_OWN_CHILD:
    and r2, r2, 0                   # AI [SL]: enter the left child from its parent
    sb r2, r0, 62
    lhu r1, r1, 24                  # r1 = node->left_child
    beq r15, r15, START_SEARCHING, true
IS_LEAF_NODE:
    and r7, r7, 0                   # AI [SL]: (the parent-bit update that was here is gone)
    lhu r2, r1, 32              # r2 - tri_index
    lbu r3, r1, 31              # r3 = tri_count
TRIANGLE_INTERSECT_LOOP:
    beq r15, r15, triangle_intersect, true
TRIANGLE_INTERSECT_RETURN:
    add r2, r2, 12                  # AI fix: index records are 12 bytes (u32 tri id + 3 x u16 vertex offsets + pad); was 6
    lbu r5, r0, 61
    and r4, r4, 0
    lw r6, r0, 56
    beq r4, r5, SHADOW_RAY_NOT_OCCLUDED, true
    and r5, r5, 0
    add r5, r5, -1
    beq r5, r6, SHADOW_RAY_NOT_OCCLUDED, true
    beq r15, r15, SHADOW_RAY_OCCLUDED, true
SHADOW_RAY_NOT_OCCLUDED:
    add r3, r3, -1
    bne r4, r3, TRIANGLE_INTERSECT_LOOP, true

    beq r15, r15, SL_ASCEND, true   # AI [SL]: leaf finished: leave it upward (SL_ASCEND restores r7 = 0 for SEND_RAY_UP)

AABB_MISS:
    beq r15, r15, SL_ASCEND, true    # AI [SL]: was: set the parent's visited bit, depth--, go to the parent

#UNCONDITIONAL BRANCH

# if (left_bitfield_check | right_bitfield_check) != 0

#UNCONDITIONAL BRANCH

SHADOW_RAY_OCCLUDED:
                                    # AI [127] (Alex): RAYS_COMPLETED++ moved to the end, after the result word is in DRAM

    # BIG TODO; Alex explain the math for ray_result_addr stuff

    # uint32_t finished_ray_high = self.ray_result_addr_high; TODO ALEX TO CONFIRM THIS CHUNK
    lw r10, RAY_RESULT_HIGH         # r10 = ray_result_high
    setmembits r10                  # set_address_bits(finished_ray_high);
    # uint32_t result_addr_low = self.ray_result_addr_low;
    lw r11, RAY_RESULT_LOW          # r11 = ray_result_low
    # AI [127]: removed `atomadd_d r12, r11, 1` here: it added 1 to the first word of the result buffer (pixel 0, bounce 0,
    #   red) on every occluded shadow ray; the finished-ray counter is RAYS_COMPLETED.

    # uint32_t pix_index = ray->pix_y;
    lhu r13, r0, 54                  # r13 = ray->pix_y
    sll r13, r13, 9                  # r13 = pix_y * 512  
    add r12, r13, 0                  # r12 = pix_y * 512
    sll r13, r13, 2                  # r13 = pix_y * 2048
    add r12, r13, r12                # r12 = pix_y * 2560

    # pix_index += ray->pix_x;
    lhu r13, r0, 52                  # r13 = ray -> pix_x 
    add r12, r13, r12                # r12 = pix_y * 2560 + pix_x = pix_index
    sll r12, r12, 8                  # r12 = pix_index <<= 8
    add r11, r12, r11                # r11 = result_addr_low + pix_index

    lbu r10, r0, 60                  # r10 = ray->bounce_count = bounce
    sll r10, r10, 6                  # r10 = bounce << 6
    add r11, r10, r11                # r11 = result_addr_low + pix_index + bounce

    lbu r10, r0, 61                  # r10 = ray->light_id = shadow
    sll r10, r10, 4                  # r10 = shadow << 4
    add r11, r10, r11                # r11 = result_addr_low = result_addr_low + pix_index + shadow << 4

    # Write 1.0 to len_sq slot to mark as occluded (blocked)
    # uint32_t one = 0x3F800000;
    lw r10, ONE                     # r10 = 0x3F800000
    add r11, r11, 12                # r11 = result_addr_low + 12
    sw_d r10, r11, 0                # store_dram_word(result_addr_low + 12, one)
    lw_d r10, r11, 0                # AI [127]: read back the result word (returns after the store landed), RAW wait,
    and r10, r10, 0                 #   then RAYS_COMPLETED++
    lw r10, RAYS_COMPLETED_HIGH
    setmembits r10
    lw r11, RAYS_COMPLETED_LOW
    atomadd_d r15, r11, 1
    lw r10, RAYS_IN_FLIGHT_HIGH         # AI [163] (Alex): this ray is done: rays in flight -1
    setmembits r10
    lw r11, RAYS_IN_FLIGHT_LOW
    atomadd_d r15, r11, -1

    # ray->active_ray = 0;
    and r7, r7, 0                   #r7 = 0
    sb r7, r0, 63                   # ray->active_ray = 0 (r7=0)

ray_done:                                # AI [115]: removed `intena 34` here ([102b]): context 15 serves NoC clone requests
    # ; if (ray->active_ray == 1) { goto start_ray_traversal; }
    and r7, r7, 0
    lb r8, r0, 63
    bne r8, r7, START_RAY_TRAVERSAL, false  # AI [285] (Alex): hint true -> false (taken 0.0% of 204869583, Y36 6-18M)

    # yield();
    yield r8
    and r7, r7, 0  # AI fix: re-zero after yield (EAT_RAY_INTERRUPT may run at any yield and clobbers r4, r6-r14)
    lw r10, NL_WANT_REQ                  # AI [198] (Alex): context 15's controller asked for help: send the request from here
    beq r10, r7, RD_REJ_DONE, true
    sw r7, NL_WANT_REQ
    jmp r8, CLONE_REQUEST                # uses r9-r14 and the link (r8) only; r7 stays 0; returns with membits = RAY_QUEUE_HIGH
RD_REJ_DONE:

    # Check local SRAM ray queue
    # uint32_t local_queue_addr = self.local_ray_queue;
    add r8, r7, RAY_QUEUE_HEAD # r8 = local_queue_addr

    # uint32_t local_ray_count = *(local_queue_addr + 8);
    add r8, r8, 8           # r8 = local_queue_addr + 8
    lw r9, r8, 0           # r9 = local_ray_count

    # if (local_ray_count > 0) { ... }
    blte r9, r7, NEGATIVE_RAY_COUNT, true  # AI [285] (Alex): hint false -> true (taken 92.2% of 204829789, Y36 6-18M)
    
    add r10, r8, 4                  # AI [270] (Alex): try_pop (see branch). r8 = RAY_QUEUE_CNT, slots at RAY_QUEUE_HEAD + 12
    add r3, r8, 1028                # end of the 16 slots
LQ_POP_SCAN:
    lw r12, r10, 44                 # peek the state (published and unclaimed = 65)
    add r6, r7, 65
    bne r12, r6, LQ_POP_NEXT, true
    add r11, r10, 44
    atomadd r12, r11, 4096          # try to claim
    beq r12, r6, LOCAL_SLOT_OK, true
    atomadd r12, r11, -4096         # lost the race: undo
LQ_POP_NEXT:
    add r10, r10, 64
    bgt r3, r10, LQ_POP_SCAN, true
    beq r15, r15, CHECK_DRAM_QUEUE, true  # nothing published (a false "empty" is allowed)
LOCAL_SLOT_OK:                      # r10 = my slot
    add r3, r10, 0
    and r7, r7, 0
    # int ray_index = ray;
    add r11, r0, 0
    and r7, r7, 0
    add r6, r7, 16
RAY_UPDATE_LOOP:
    beq r7, r6, RAY_UPDATE_LOOP_DONE, false  # AI [285] (Alex): hint true -> false (taken 5.9% of 137832388, Y36 6-18M)
    # uint32_t ray_word = *(ray_src);
    lw r12, r10, 0
    # *(ray_index) = ray_word;
    sw r12, r11, 0
    # ray_src = ray_src + 4;
    add r10, r10, 4
    # ray_index = ray_index + 4;
    add r11, r11, 4
    add r7, r7, 1
    beq r15, r15, RAY_UPDATE_LOOP, true
RAY_UPDATE_LOOP_DONE:
    and r7, r7, 0
    add r8, r3, 44                  # AI [270]: free the slot: remove my claims (1 + 64 + 4096)
    atomadd r8, r8, -4161
    add r8, r7, RAY_QUEUE_CNT       # AI [270]: count--
    atomadd r8, r8, -1
    # ray->leaf_node_starting_point = self.branch_local_leaf_index;
    lw r8, ROOT_NODE_ID             # AI fix: word 40 = 0x80000000 | node_id marks a ray that will return to the parent branch's
    or r12, r12, 0xFFFF             #   receiver half, which resumes above its treelet. Was BRANCH_LOCAL_LEAF_INDEX (never computed, -1).
    sll r12, r12, 31
    or r8, r8, r12
    sw r8, r0, 40
    # ray->active_ray = 1;
    add r7, r7, 1
    sb r7, r0, 63           # ray->active_ray = 1 (r7=0)
    lw r1, ROOT_NODE_ADDRESS
    # goto start_ray_traversal;
    beq r15, r15, START_RAY_TRAVERSAL, true
NEGATIVE_RAY_COUNT:
    # uint8_t flushing_queue = *(self.local_queue_flushing);
    lw r8, LOCAL_QUEUE_FLUSHING # r8 = local_queue_flushing (AI [62]: the value; the old `lbu r8, r8, 0` then read SRAM[value])
    # if (flushing_queue != 0){ goto inf_loop; }
    bne r8, r7, FLUSH_PARK, false  # AI [63]: was INF_LOOP (never resumed)   AI [285] (Alex): hint true -> false (taken 0.1% of 188834873, Y36 6-18M)
CHECK_DRAM_QUEUE:
    # yield();
    yield r8
    getclk r9                            # AI [258] (Alex): adaptive empty-poll back-off per core (leaf only). An empty poll sets the
    lw r10, POLL_EMPTY_TS                #   window to 64 cycles (if 0) or doubles it, up to 1024; any poll that finds rays resets it to 0.
    sub r10, r9, r10                     #   A context skips the DRAM read while the last empty poll is younger than the window. Busy
    lw r7, POLL_WIN                      #   queues never back off; dead ones decay to one read per core per 1024 cycles. ([251]'s fixed
    bgt r7, r10, NO_DRAM_RAYS, false     #   2048 left half the idle-loop contexts waiting while rays sat in DRAM: Y17 7.23M.)
    # int queue_address_low = self.ray_queue_address_low;
    lw r9, RAY_QUEUE_LOW # r9 = low address word of my node's DRAM ray queue
    # int queue_address_high = self.ray_queue_address_high;
    lw r10, RAY_QUEUE_HIGH
    # set_address_bits(queue_address_high);
    setmembits r10
    # int cur_ray_count = load_dram_word(queue_address_low + 8);
    add r9, r9, 8           # r9 = queue_address_low + 8
    lw_d r11, r9, 0       # r11 = cur_ray_count

    # if (cur_ray_count > 0) { ... }
    and r7, r7, 0
    bgt r11, r7, CDQ_RAYS, false  # AI [258]: rays waiting: reset the window below   AI [285] (Alex): hint true -> false (taken 4.2% of 114197736, Y36 6-18M)
    getclk r10                           # AI [258]: empty: note the time and grow the window
    sw r10, POLL_EMPTY_TS
    lw r10, POLL_WIN
    add r10, r10, r10                    #   double
    bne r10, r7, CDQ_WIN_NONZERO, true
    add r10, r7, 64                      #   was 0: start at 64 (r7 = 0)
CDQ_WIN_NONZERO:
    add r11, r7, 1024                    #   cap 1024 (r11 = count <= 0, not needed)
    blte r10, r11, CDQ_WIN_STORE, false  # AI [285] (Alex): hint true -> false (taken 5.9% of 109351101, Y36 6-18M)
    add r10, r11, 0
CDQ_WIN_STORE:
    sw r10, POLL_WIN
    beq r15, r15, NO_DRAM_RAYS, true
CDQ_RAYS:
    sw r7, POLL_WIN                      # AI [258]: rays: window 0 (r7 stays 0)

    # if (backlog > 128 rays) { ... }
    lw_d r10, r9, -4                # AI [238] (Alex): "full" = backlog (tail - head), not count (count never exceeds the 256 published
    lw_d r11, r9, -8                #   slots, so it missed producers waiting for a slot). r9 = queue_address_low + 8.
    sub r10, r10, r11               #   r10 = tail - head (bytes, 64 per ray)
    add r7, r7, 8192                # AI [244] (Alex): busy when the backlog exceeds 128 rays (was 256; r7 = 0 here)
    blte r10, r7, DONT_ASK_FOR_HELP, true   # at most 128 rays: no streak entry
    getclk r9                       # AI [231] (Alex, Y1): BUSY: 3 pulls with a backlog over 128 rays within Y1_PULL_WIN (50K) -> ask
    lw r10, PULL_T1                 #   for help. PULL_T1/PULL_T2 = times of the two previous full pulls (SRAM only, no yield).
    lw r11, PULL_T2
    sw r11, PULL_T1
    sw r9, PULL_T2
    and r7, r7, 0
    beq r10, r7, CHECK_CUR_RAY_COUNT, true   # fewer than 3 so far (r7 = 0 on every path from here)
    sub r10, r9, r10
    lw r11, Y1_PULL_WIN
    blte r11, r10, CHECK_CUR_RAY_COUNT, false  # the 3rd-last is older than the window   AI [285] (Alex): hint true -> false (taken 2.1% of 21801, Y36 6-18M)
    sw r7, PULL_T1                  # start over after asking
    sw r7, PULL_T2
    lw r9, RAY_QUEUE_LOW                 # AI [244g] (Alex): post in proportion to need: p = min(1, backlog per owner / 64 rays).
    lw_d r10, r9, 4                      #   A hammered node (64+ rays per owner) posts from every owner at every trigger; a node just
    lw_d r11, r9, 0                      #   over the line posts rarely. Test: owners * rand12 < backlog bytes (64 B per ray).
    sub r10, r10, r11                    #   r10 = backlog bytes (main queue)
    lw_d r11, r9, 24                     #   r11 = owners
    getclk r12
    sll r13, r15, 7
    xor r12, r12, r13
    srl r13, r12, 11
    xor r12, r12, r13
    and r12, r12, 0xFFF                  #   rand12
    mul r11, r11, r12
    bgt r11, r10, DONT_ASK_FOR_HELP, false  # AI [285] (Alex): hint true -> false (taken 7.6% of 21352, Y36 6-18M)
    jmp r8, CLONE_REQUEST           # uses r9-r14 and the link (r8) only; r7 stays 0
DONT_ASK_FOR_HELP:
    and r7, r7, 0
CHECK_CUR_RAY_COUNT:
    # int cur_ray_count_check = atomic_add_dram(queue_address_low + 8, -1);
    lw r9, RAY_QUEUE_LOW # r9 = low address word of my node's DRAM ray queue
    add r9, r9, 8           # r9 = queue_address_low + 8
    atomadd_d r11, r9, -1       # r11 = cur_ray_count_check, decrement    
    #if (cur_ray_count_check <= 0)
    # {
    #     atomic_add_dram(queue_address_low + 8, 1);
    #     goto ray_done;
    # }
    and r7, r7, 0
    bgt r11, r7, PROCEED_TO_READ_RAY, false  # AI [285] (Alex): hint true -> false (taken 9.5% of 4846723, Y36 6-18M)

    atomadd_d r11, r9, 1
    beq r15, r15, ray_done, true
PROCEED_TO_READ_RAY:
    # int head = atomic_add_dram(queue_address_low, 64);
    lw r9, RAY_QUEUE_LOW # r9 = low address word of my node's DRAM ray queue
    and r7, r7, 0
    add r7, r7, 64
    atomadd_d r10, r9, r7       # r10 = head, advance head by 64 bytes
    add r8, r10, 1              # AI [178]: r8 = t + 1, the published seq to wait for (r8 is reloaded below)

    # queue_address_low = queue_address_low + 536; // skip header + core_slots to ray data
    add r9, r9, 16228                 # r9 = queue_address_low + 536 (start of ray slots)
    # head = head & 0x00003FFF;
    and r10, r10, 0x3FFF            # r10 = head & 0x3FFF (ring buffer mask for 16KB queue) TODO ALEX THE "AND" ALSO THE OFFSET 
    # queue_address_low += head;
    add r9, r9, r10               # r9 = queue_address_low + 536 + head (ray slot address)

WAIT_FOR_WRITE:
    lw_d r10, r9, 44             # AI [178]: slot.seq (was the valid byte at +63)
    beq r10, r8, WFW_READY, true # published: copy it
    jmp r13, RELAX                  # AI [178] (Alex): relax() = 3 switchctx between far re-reads
    beq r15, r15, WAIT_FOR_WRITE, true
WFW_READY:

    # int ray_index = ray;
    add r11, r0, 0
    and r7, r7, 0
    add r6, r7, 16
WRITE_TO_RAY_IDX_LOOP:
    # for (int i = 0; i < 16; i++)
    # {
    #     *(ray_index) = load_dram_word(queue_address_low);
    #     queue_address_low = queue_address_low + 4;
    #     ray_index = ray_index + 4;
    # }
    beq r7, r6, WRITE_TO_RAY_IDX_LOOP_DONE, false  # AI [285] (Alex): hint true -> false (taken 5.9% of 7836338, Y36 6-18M)

    lw_d r12, r9, 0           # r12 = load_dram_word(queue_address_low)
    sw r12, r11, 0         # *(ray_index) = ray_word
    add r9, r9, 4           # queue_address_low = queue_address_low + 4
    add r11, r11, 4         # ray_index = ray_index + 4
    add r7, r7, 1
    beq r15, r15, WRITE_TO_RAY_IDX_LOOP, true
WRITE_TO_RAY_IDX_LOOP_DONE:
    lw r1, ROOT_NODE_ADDRESS
    and r7, r7, 0           # AI fix: r7 was 16 (loop counter), so the slot's ready byte was set to 16 instead of cleared
    # write_dram_byte(queue_address_low - 1, 0); // mark consumed
    add r8, r8, 16383       # AI [178] (Alex): free the slot for the next lap: store seq = t + 1 + 16383 = t + 16384
    sw_d r8, r9, -20        #   (r9 = slot + 64 after the copy; was: clear the valid byte)
    # ray->leaf_node_starting_point = self.branch_local_leaf_index;
    lw r8, ROOT_NODE_ID             # AI fix: word 40 = 0x80000000 | node_id marks a ray that will return to the parent branch's
    or r12, r12, 0xFFFF             #   receiver half, which resumes above its treelet. Was BRANCH_LOCAL_LEAF_INDEX (never computed, -1).
    sll r12, r12, 31
    or r8, r8, r12
    sw r8, r0, 40          # ray->leaf_node_starting_point = branch_local_leaf_index
    # goto start_ray_traversal;   
    beq r15, r15, START_RAY_TRAVERSAL, true 
NO_DRAM_RAYS:
    jmp r13, RELAX_12               # AI [218] (Alex): 3 switchctx after an empty DRAM queue poll before the next search pass
                                    # (X15: CHECK_DRAM_QUEUE was 50.6M stack-4 reads per 1M cycles)
                                    # AI [283] (Alex): 3 more CD_IDLE_SW-sized back-offs (9 switchctx) on an empty search pass (local
                                    # and DRAM queues empty, or the DRAM poll skipped by the [258] window). Y31/Y16r snapshots 16-80M:
                                    # ~30% of leaf contexts search, 82-90% of them on cores that also hold rays, taking their issue slots.
    beq r15, r15, CHECK_DONE, true  # AI [95]: original in-place emergency switch disabled (count +1 never undone, no drain or owner-list
                                    #   handoff). Emergency entries are taken by idle cores through the clone-reboot path (CLONE_POLL_REQUEST).

    # yield();
CD_IDLE_SW:                              # AI [222] (Alex): idle back-off (only reached from CHECK_DONE; the line above is an unconditional jump)
#AI[381] jmp r13, RELAX                  # relax()
    jmp r13, RELAX_12                    # AI [381] (Alex): idle back-off uses the long sleep too (was RELAX, which the far re-read waits share)
    beq r15, r15, ray_done, true

RELAX_12:                                # AI [333] (Claude): 12 switchctx (4 x relax()), link r13. Call: jmp r13, RELAX_12 (NO_DRAM_RAYS)
#AI[381] switchctx 500                        # AI [378] (Alex): one sleep of 500 cycles replaces the chain of 9 switchctx
#AI[384] switchctx 1200                       # AI [381] (Alex): longer sleep for 1 lane. Y68 vs Y65: the [378] sleeps were shorter than the old chains took on a 1-lane core (each plain switchctx waited a round of the other contexts), so idle passes ran 81% more often (12 + 3 old switchctx ~1,350 cycles per idle pass; now 2 x 1200 per pass)
    switchctx 2500                       # AI [384] (Alex: only N changes): idle search back-off 2500 (was 1200): new rays over the NoC wake it
    jmp r15, r13                         # AI [378]: return / retry right after the sleep
    switchctx                            # AI [378]: unreachable filler (keeps every address unchanged)
    switchctx                            # AI [378]: unreachable filler (keeps every address unchanged)
    switchctx                            # AI [378]: unreachable filler (keeps every address unchanged)
    switchctx                            # AI [378]: unreachable filler (keeps every address unchanged)
    switchctx                            # AI [378]: unreachable filler (keeps every address unchanged)
    switchctx                            # AI [378]: unreachable filler (keeps every address unchanged)
    switchctx                            # AI [378]: unreachable filler (keeps every address unchanged)
RELAX:                                   # AI [333] (Claude): relax() = 3 switchctx (back-off between far re-reads), link r13. Call: jmp r13, RELAX
#AI[381] switchctx 150                        # AI [378] (Alex): one sleep of 150 cycles replaces the chain of 3 switchctx
    switchctx 250                        # AI [381] (Alex): longer sleep for 1 lane. Y68 vs Y65: the [378] sleeps were shorter than the old chains took on a 1-lane core (each plain switchctx waited a round of the other contexts), so idle passes ran 81% more often (old 3-chain ~270 cycles)
    jmp r15, r13                         # AI [378]: return / retry right after the sleep
    switchctx                            # AI [378]: unreachable filler (keeps every address unchanged)
    switchctx                            # AI [378]: unreachable filler (keeps every address unchanged)
RELAX_R8:                                # AI [333] (Claude): relax() with link r8, for EMERG_POP_WAIT (r13 is live there)
#AI[381] switchctx 150                        # AI [378] (Alex): one sleep of 150 cycles replaces the chain of 3 switchctx
    switchctx 250                        # AI [381] (Alex): longer sleep for 1 lane. Y68 vs Y65: the [378] sleeps were shorter than the old chains took on a 1-lane core (each plain switchctx waited a round of the other contexts), so idle passes ran 81% more often (old 3-chain ~270 cycles)
    jmp r15, r8                          # AI [378]: return / retry right after the sleep
    switchctx                            # AI [378]: unreachable filler (keeps every address unchanged)
    switchctx                            # AI [378]: unreachable filler (keeps every address unchanged)

CHECK_DONE:
    # is_idle_leaf();
    jmp r2, CLONE_IDLE_HOOK              # AI [53]: was is_idle_leaf (threshold test inverted, ray counter never incremented)
    yield r8                             # yield()
    and r2, r2, 0                        # AI [135] (Alex): poll RAYS_COMPLETED only on every 64th idle pass of this core
    add r2, r2, DONE_POLL_CNT            #   (all contexts share the count). The poll was ~62 requests/cycle into stack 0 in run 103.
    atomadd r3, r2, 1
    and r3, r3, 63
    and r2, r2, 0
#AI[222] bne r3, r2, ray_done, true
    bne r3, r2, CD_IDLE_SW, true         # AI [222] (Alex): idle pass without the done poll: 3 switchctx before the next pass
    lw r2, RAYS_COMPLETED_HIGH           # AI [163]: frame done = RAYS_COMPLETED >= MAX_RAYS (a miss counts its whole skipped subtree)
    setmembits r2
    lw r2, RAYS_COMPLETED_LOW
    lw_d r3, r2, 0                       # rays finished
    lw r4, REBOOT_AT                     # AI [293] (Alex): end-of-frame reboot. Once fewer than 5K rays are left (RAYS_COMPLETED >=
    bgt r4, r3, EPOCH_NO, true           #   REBOOT_AT = MAX_RAYS - 5000, compared with the value just loaded: no extra DRAM op) every
    and r14, r14, 0                      #   core goes back to its first-boot node once, so every node has a core for the tail.
#AI[295]lw r4, 65524                         #   SRAM 65524 (unused interrupt-vector slot of pipe 61, never written by the bootloader or
    lw r4, 57332                         # AI [295]: 56 KB SRAM: top-of-SRAM slot moved down 8192 (was 65524)
    bne r4, r14, EPOCH_NO, true          #   the image) = 1 once this core has done it. SRAM 65528 (pipe 62) = home q, first boot.
#AI[295]lw r5, 65528
    lw r5, 57336                         # AI [295]: 56 KB SRAM: top-of-SRAM slot moved down 8192 (was 65528)
    and r6, r5, 0x7FFF                   # home q (bit 15 = my first boot was a branch node)
    lw r4, ROOT_NODE_ID
    beq r4, r6, EPOCH_DONE, false        # already on my home node
    add r4, r14, CLONE_BUSY
    atomadd r4, r4, 1
    bne r4, r14, EPOCH_NO, false         # a switch is in progress: try again at a later poll
    srl r5, r5, 15
    bne r5, r14, EPOCH_TGT, false        # branch home: no flag (branch nodes keep an owner and are never swept)
    lw r4, EMERGENCY_QUEUE_HIGH          # leaf home: take its flag as a sweep does (0 = not queued, in nobody's hand)
    setmembits r4
    lw r4, EMERG_FLAG_LOW
    sll r5, r6, 2
    add r4, r4, r5
    atomadd_d r5, r4, 1
    beq r5, r14, EPOCH_TGT, true
    sw r14, CLONE_BUSY                   # someone already has my home node (queued or on the way): leave it to them
    beq r15, r15, EPOCH_DONE, true
EPOCH_TGT:
    add r4, r14, 1
    sll r4, r4, 29
    or r4, r4, r6
    sw r4, CLONE_TGT                     # swept-node target (bit 29 | q): context 0 drains, leaves my node and reboots there; a
    getclk r4                            #   failed switch puts q on the emergency queue (CLONE_FAIL), as for a sweep
    sw r4, CLONE_TGT_TIME
    sw r14, CLONE_TAKEN
EPOCH_DONE:
    add r4, r14, 1
#AI[295]sw r4, 65524
    sw r4, 57332                         # AI [295]: 56 KB SRAM: top-of-SRAM slot moved down 8192 (was 65524)
EPOCH_NO:
    lw r4, MAX_RAYS                      # 2560 * 1440 * 16 = 58,982,400
    bgt r4, r3, ray_done, true           # if (max_rays > finished) goto ray_done  (was !=)
    srl r2, r15, 4                       # AI [337] (Claude): only cores on stack 0, where RAY_RESULT, FRAME_BUF and PIXEL_DONE live,
    srl r14, r2, 12                      #   run the final pass: their reads go over the 2,048 GB/s core link instead of queueing at stack
    srl r2, r2, 5                        #   0's stack-network ejection port (Y43, 256 GB/s: 236M reads at 16 per cycle, ~15M cycles).
    and r2, r2, 3                        #   Stack = (core >> 12) * 4 + ((core >> 5) & 3) ([152]), so stack 0 = both parts 0.
    or r2, r2, r14                       #   Other cores park in INF_LOOP. Uses r2 and r14 only (r2 is rewritten below).
    and r14, r14, 0
    bne r2, r14, INF_LOOP, false
    and r14, r14, 0                      # AI [163]: one context per core runs the getowner below. CLONE_BUSY is never given back, so no
    add r2, r14, CLONE_BUSY              #   clone (the other getowner) can start on this core afterwards; a clone in progress makes
    atomadd r2, r2, 1                    #   us wait for a later poll. Recruits see the slot taken and NACK.
    bne r2, r14, ray_done, true

# below is the final pass of the main loop, calculating the color of the final image
# AI [163] (Alex): rewritten. All 16 contexts (was setctx 14, counted from the current context) take 64-pixel chunks from a global
#   counter (PIXEL_NEXT = PIXEL_DONE + 4) until all 3,686,400 pixels are taken, so any core that never gets here is covered by the
#   others. Composes all 4 bounce levels (was 3), clamps, writes one packed word per pixel with sw_d (was sb, an SRAM store, from an
#   all-zero byte table), and adds 64 to PIXEL_DONE per chunk once its stores landed. The sim stops when PIXEL_DONE = 3,686,400.
    getowner                             # get_thread_ownership()
    setctx 16                            # all contexts runnable
    relinquish true                      # relinquish_ownership(1): every context continues below
    and r14, r14, 0
    add r4, r14, RAY_ARRAY               # r4 = &RAY_ARRAY (scratch area for register pressure; no rays are left)
    and r5, r15, 0xF                     # r5 = thread_index
    sll r5, r5, 6                        # r5 <<= 6 (64 bytes per thread scratch slot)
    add r4, r4, r5                       # r4 = thread-local scratch base
FP_CHUNK:
    lw r2, PIXEL_DONE_HIGH
    setmembits r2
    lw r2, PIXEL_DONE_LOW
    add r2, r2, 4                        # PIXEL_NEXT
    atomadd_d r1, r2, 64                 # r1 = first pixel of my chunk
    lw r3, NUM_PIXELS
    blte r3, r1, INF_LOOP, true          # every chunk taken: park
    add r3, r1, 64
    sw r3, r4, 40                        # chunk end
LOOP_PIXEL:
    lw r0, RAY_RESULT_HIGH               # uint32_t pixel_addr_high = self.ray_result_addr_high
    setmembits r0
    lw r0, RAY_RESULT_LOW
    sll r2, r1, 8                        # 256 bytes of results per pixel
    add r0, r0, r2                       # r0 = this pixel's 4 bounce records
    add r2, r14, 3                       # uint32_t bounce = NUM_BOUNCES - 1  (AI [163]: 4 levels, bounce_count 0..3)
    sw r14, r4, 0                        # carried_r = 0.0f
    sw r14, r4, 4                        # carried_g = 0.0f
    sw r14, r4, 8                        # carried_b = 0.0f
BOUNCE_LOOP:
    lw r5, RAY_RESULT_HIGH               # AI [163]: RECIPROCAL leaves membits garbage
    setmembits r5
    sll r5, r2, 6                        # uint32_t bounce_addr = bounce << 6 (64 bytes per bounce slot)
    add r5, r0, r5                       # bounce_addr += pixel_addr_low
    lw_d r6, r5, 0                       # float sr = load_dram_word(bounce_addr)
    lw_d r7, r5, 4                       # float sg
    lw_d r8, r5, 8                       # float sb
    lw_d r9, r5, 12                      # float metallic (AI [163]: COMPLETE_RAY now stores it at +12, was +16 = light 1's red)
    sw r6, r4, 12                        # scratch->sr = sr
    sw r7, r4, 16                        # scratch->sg = sg
    sw r8, r4, 20                        # scratch->sb = sb
    sw r9, r4, 24                        # scratch->metallic = metallic
    sw r14, r4, 28                       # acc_r = 0.0f
    sw r14, r4, 32                       # acc_g = 0.0f
    sw r14, r4, 36                       # acc_b = 0.0f
    add r5, r5, 16                       # shadow_addr = bounce_addr + 16 (light slots 1..3)
    and r6, r6, 0                        # uint32_t light = 0
SHADOW_LOOP:
    lw_d r9, r5, 12                      # uint32_t len_sq = load_dram_word(shadow_addr + 12)
    beq r9, r14, SHADOW_SKIP, false      # AI [163]: 0 = no record (no hit at this level). Occluded = 1.0 with light rgb 0: adds 0.
#AI[205]     jmp r10, RECIPROCAL                  # float atten = reciprocal(len_sq)  -- result in r9 (clobbers r11-r14 and membits)
    add r8, r9, 0                        # AI [205] (Alex): match the CUDA reference (kShadow: k = intensity * ndotL, no distance falloff).
    jmp r9, INV_SQRT                     #   The slot holds light_rgb * N.(L - P) = light_rgb * dist * cos, so atten = 1/sqrt(len_sq) = 1/dist
    lw r9, LIGHT_INTENSITY               #   gives light_rgb * cos. Was 1/len_sq = cos/dist: ~0.0015, a black frame at this scene scale
    fpmul.32 r9, r9, r8                  # atten = LIGHT_INTENSITY / sqrt(len_sq) (INV_SQRT restored membits; r10-r14 clobbered)
    and r14, r14, 0
    lw r7, RAY_RESULT_HIGH
    setmembits r7
    lw_d r7, r5, 0                       # float lr = load_dram_word(shadow_addr)
    lw_d r8, r5, 4                       # float lg
    lw_d r10, r5, 8                      # float lb
    fpmul.32 r7, r7, r9                  # lr *= atten
    fpmul.32 r8, r8, r9                  # lg *= atten
    fpmul.32 r10, r10, r9                # lb *= atten
    lw r11, r4, 28                       # r11 = acc_r
    lw r12, r4, 32                       # r12 = acc_g
    lw r13, r4, 36                       # r13 = acc_b
    fpadd.32 r11, r11, r7                # acc_r += lr
    fpadd.32 r12, r12, r8                # acc_g += lg
    fpadd.32 r13, r13, r10               # acc_b += lb
    sw r11, r4, 28                       # store acc_r
    sw r12, r4, 32                       # store acc_g
    sw r13, r4, 36                       # store acc_b
SHADOW_SKIP:
    add r5, r5, 16                       # shadow_addr += 16 (next light slot)
    add r6, r6, 1                        # light += 1
    add r7, r14, 3                       # r7 = NUM_LIGHTS (3)
    bgt r7, r6, SHADOW_LOOP, true        # if (light < NUM_LIGHTS) goto shadow_loop

    lw r6, r4, 28                        # r6 = acc_r
    lw r7, r4, 32                        # r7 = acc_g
    lw r8, r4, 36                        # r8 = acc_b
    lw r9, r4, 12                        # r9 = sr
    lw r10, r4, 16                       # r10 = sg
    lw r11, r4, 20                       # r11 = sb
    lw r12, r4, 24                       # r12 = metallic
    lw r13, ONE                          # r13 = 1.0f
    fpsub.32 r13, r13, r12               # float inv_metallic = 1.0f - metallic
    fpmul.32 r6, r6, r9                  # float diffuse_r = acc_r * sr
    fpmul.32 r7, r7, r10                 # float diffuse_g = acc_g * sg
    fpmul.32 r8, r8, r11                 # float diffuse_b = acc_b * sb
    fpmul.32 r6, r6, r13                 # diffuse_r *= inv_metallic
    fpmul.32 r7, r7, r13                 # diffuse_g *= inv_metallic
    fpmul.32 r8, r8, r13                 # diffuse_b *= inv_metallic
    lw r13, r4, 0                        # r13 = carried_r
    fpmul.32 r13, r13, r9                # carried_r *= sr
#AI[205] fpmul.32 r13, r13, r12               # carried_r *= metallic   AI [205] (Alex): CUDA: throughput *= M every bounce; metallic only gates the direct term (1 - metallic)
    fpadd.32 r6, r6, r13                 # new carried_r = diffuse_r + carried_r * sr * metallic
    sw r6, r4, 0                         # store new carried_r
    lw r13, r4, 4                        # r13 = carried_g
    fpmul.32 r13, r13, r10               # carried_g *= sg
#AI[205] fpmul.32 r13, r13, r12               # carried_g *= metallic   AI [205] (Alex): CUDA: throughput *= M every bounce; metallic only gates the direct term (1 - metallic)
    fpadd.32 r7, r7, r13                 # new carried_g
    sw r7, r4, 4                         # store new carried_g
    lw r13, r4, 8                        # r13 = carried_b
    fpmul.32 r13, r13, r11               # carried_b *= sb
#AI[205] fpmul.32 r13, r13, r12               # carried_b *= metallic   AI [205] (Alex): CUDA: throughput *= M every bounce; metallic only gates the direct term (1 - metallic)
    fpadd.32 r8, r8, r13                 # new carried_b
    sw r8, r4, 8                         # store new carried_b
    add r2, r2, -1                       # bounce -= 1
    blte r14, r2, BOUNCE_LOOP, true      # if (bounce >= 0) goto bounce_loop
BOUNCE_DONE:
    lw r13, ONE                          # r13 = 1.0f
    lw r9, FP_COLOR_MAX                  # AI [163]: just below 2.0. Byte = top 8 mantissa bits of clamp(c, 0, 1) + 1.0 (linear; the
    lw r10, r4, 0                        #   FLOAT_TO_BYTE_RGB_TABLE it used was never filled, all 0, and values >= 1 wrapped)
    lw r11, r4, 4
    lw r12, r4, 8
    fpminmax.32 r10, r10, r14, true      # max(c, 0)
    fpminmax.32 r11, r11, r14, true
    fpminmax.32 r12, r12, r14, true
    fpadd.32 r10, r10, r13               # c += 1.0f
    fpadd.32 r11, r11, r13
    fpadd.32 r12, r12, r13
    fpminmax.32 r10, r10, r9, false      # min(c, 1.99...)
    fpminmax.32 r11, r11, r9, false
    fpminmax.32 r12, r12, r9, false
    srl r10, r10, 15                     # top 8 mantissa bits
    srl r11, r11, 15
    srl r12, r12, 15
    and r10, r10, 0xFF                   # red byte
    and r11, r11, 0xFF                   # green byte
    and r12, r12, 0xFF                   # blue byte
    sll r11, r11, 8
    sll r12, r12, 16
    or r10, r10, r11
    or r10, r10, r12                     # 0x00BBGGRR
    lw r13, FRAME_BUF_HIGH               # uint32_t pixel_addr_high = self.frame_buffer_high
    setmembits r13
    lw r13, FRAME_BUF_LOW                # 200000 (stack 0; free up to the random table at 60,000,004)
    sll r9, r1, 2                        # 4 bytes per pixel, row-major 2560 x 1440 (pixel = y * 2560 + x, as in COMPLETE_RAY)
    add r13, r13, r9
    sw_d r10, r13, 0                     # store_dram_word(frame_buf + pixel * 4, rgb)
    add r1, r1, 1                        # next pixel
    lw r3, r4, 40                        # chunk end
    bgt r3, r1, LOOP_PIXEL, true
    lw_d r3, r13, 0                      # read back the last store (RAW wait) so PIXEL_DONE counts only landed pixels
    and r3, r3, 0
    lw r13, PIXEL_DONE_HIGH              # uint32_t finished_pixel_high = self.finished_pixel_high
    setmembits r13
    lw r13, PIXEL_DONE_LOW
    atomadd_d r3, r13, 64                # atomic_add_dram(finished_pixel_low, 64)
    beq r15, r15, FP_CHUNK, true

FLUSH_PARK:                              # AI [63]: park while LOCAL_QUEUE_FLUSHING is set, then go back to the main loop
    yield r8
    lw r8, PARKED                        # AI [286] (Alex): parked: context 0 takes a target (busy entry from context 15) or polls the
    and r7, r7, 0                        #   emergency queue; the hook returns at once in other contexts
    beq r8, r7, FP_NOT_PARKED, true
    jmp r2, CLONE_IDLE_HOOK
FP_NOT_PARKED:                           # AI [286]
    lw r8, LOCAL_QUEUE_FLUSHING
    and r7, r7, 0
#AI[285]bne r8, r7, FLUSH_PARK, true
    bne r8, r7, FLUSH_PARK, false  # AI [285] (Alex): hint true -> false (taken 45.9% of 189662, Y36 6-18M)
    beq r15, r15, ray_done, true
INF_LOOP:
    switchctx 65535                      # AI [386] (Alex): parked for the rest of the frame: sleep 65535 instead of yield (no interrupts served)
#AI[386]yield r8                            # yield()
    beq r15, r15, INF_LOOP, true         # goto inf_loop

# ---------------------------------------------------------------------------------------------
# AI [53] CORE CLONING (static-copy donation). See AI_AUTOMATED_CHANGES.txt [53] for the protocol.
# CLONE_IDLE_HOOK: called from the idle path with link r2. Context 0 only. Returns with r14 = 0.
#   Clobbers r3-r13 and membits.
# ---------------------------------------------------------------------------------------------
CLONE_IDLE_HOOK:
    and r14, r14, 0
    and r3, r15, 0xF
    bne r3, r14, CLONE_HOOK_RET2, true   # context 0 only. AI fix [121]: was CLONE_HOOK_RET, whose [97] give-back let every idle context
                                         #   hand back context 0's emergency claim (CLONE_EMERG) while context 0 was draining for it; the
                                         #   donation then reloaded REASSIGN = 0 and CLONE_EMERG = 0, so r5 = -1 = emergency q 0xFFFF,
                                         #   booted the all-zero template and froze in FIND_BRANCH_NODE (run 90: 1211 cores).
    lw r3, CLONE_TGT                     # AI [162]: a recruit request (set by context 15) is waiting for me
    beq r3, r14, CLONE_NO_TGT, true
    add r4, r14, CLONE_TAKEN
    atomadd r4, r4, 1                    # take it; context 15 times out untaken ones with the same counter
#AI[285]bne r4, r14, CLONE_HOOK_RET2, true   # context 15 won: it NACKs and clears the slot
    bne r4, r14, CLONE_HOOK_RET2, false  # AI [285] (Alex): hint true -> false (taken 0.0% of 4547, Y36 6-18M)
    beq r15, r15, CLONE_HAVE_TARGET, true
CLONE_NO_TGT:
    lw r3, PREVIOUSLY_IDLE
    bne r3, r14, CLONE_EMERG_POLL, false # AI [162]: registered idle: look at the emergency queue
    getclk r3                            # AI [266] (Alex): a working leaf core also takes an emergency entry when its node can spare it:
    lw r4, EMERG_POLL_NEXT               #   2+ owners and a DRAM backlog under 1 ray per owner. One look per EMERG_POLL_WINDOW (5K cycles),
    bgt r4, r3, LSW_START, true          #   shared with the idle path; emergency queue count first (usually 0), then my node's header.
    lw r6, EMERGENCY_QUEUE_HIGH          #   Y19 16M: 220 entries waiting with ~95 idle cores, while 5699/6338 still had 580/362 owners.
    setmembits r6
    lw r6, EMERGENCY_QUEUE_LOW
    lw_d r7, r6, 8                       #   entries waiting
    blte r7, r14, ES_NO, true
    lw r6, RAY_QUEUE_HIGH
    setmembits r6
    lw r6, RAY_QUEUE_LOW
    lw_d r7, r6, 24                      #   owners of my node
    add r8, r14, 1
#AI[285]blte r7, r8, ES_NO, true             #   sole owner: stay
    blte r7, r8, ES_NO, false  # AI [285] (Alex): hint true -> false (taken 16.4% of 265343, Y36 6-18M)
    lw_d r8, r6, 4
    lw_d r9, r6, 0
    sub r8, r8, r9                       #   backlog bytes (tail - head)
    sll r9, r7, 6                        #   owners * 64 bytes = 1 ray per owner
    bgt r9, r8, CLONE_EMERG_POLL, true   #   under 1 ray per owner: I can be spared (CLONE_EMERG_POLL claims as for an idle core)
ES_NO:
    lw r4, EMERG_POLL_WINDOW             #   not now: next look in one window
    add r4, r3, r4
    sw r4, EMERG_POLL_NEXT
#AI[211]     beq r15, r15, CLONE_HOOK_RET, true   # AI [198] (Alex): idle registration now in NL_TICK on context 15 (code below kept)
    beq r15, r15, LSW_START, true        # AI [211] (Alex): not registered idle: the leaf sweep (was CLONE_HOOK_RET)
CLONE_EMERG_POLL:                        # AI [162]: a registered idle core takes ownerless nodes (at most one look per EMERG_POLL_WINDOW)
    getclk r3
    lw r4, EMERG_POLL_NEXT
    bgt r4, r3, CLONE_HOOK_RET2, true
    lw r4, EMERG_POLL_WINDOW
    add r4, r3, r4
    sw r4, EMERG_POLL_NEXT
    lw r6, EMERGENCY_QUEUE_HIGH
    setmembits r6
    lw r6, EMERGENCY_QUEUE_LOW
    lw_d r7, r6, 8                       # entries waiting
#AI[211]     blte r7, r14, CLONE_HOOK_RET2, true
    blte r7, r14, LSW_START, true        # AI [211]: nothing on the emergency queue: the leaf sweep
    add r4, r14, CLONE_BUSY
    atomadd r4, r4, 1                    # the clone slot (shared with context 15's recruit handler)
#AI[285]bne r4, r14, CLONE_HOOK_RET2, true   # taken: a recruit request holds it
    bne r4, r14, CLONE_HOOK_RET2, false  # AI [285] (Alex): hint true -> false (taken 2.3% of 183278, Y36 6-18M)
    add r4, r14, 1
    sll r4, r4, 28                       # target: the emergency queue. Nothing is popped until the switch is certain.
    sw r4, CLONE_TGT
    sw r4, CLONE_TAKEN                   # mine (context 15 never times it out)
CLONE_HAVE_TARGET:
    and r9, r9, 0                        # r9 = 0: core not stopped yet
    jmp r13, CLONE_SAFE_CHECK            # quick check before draining
    add r3, r14, 1                       # AI [63]: drain first. With LOCAL_QUEUE_FLUSHING set the intake handler rejects new rays
    sw r3, LOCAL_QUEUE_FLUSHING          #   and idle contexts park in FLUSH_PARK; in-flight rays finish normally.
    getclk r3                            # AI [145]: r3 = drain start cycle (r2, r3, r5 survive yields; r4, r6-r14 do not)
CLONE_DRAIN_WAIT:
    yield r8
    and r14, r14, 0
    getclk r4                            # AI [145] (Alex): drain timeout back (removed in [98] on "the drain always finishes"). It does not
    sub r4, r4, r3                       #   when a context holds a ray it cannot push (target DRAM queue full: ENSURE_SPACE_IN_QUEUE forever):
    lw r6, NACK_TIMEOUT                  #   run 111 ended with ~24% of leaf contexts parked in FLUSH_PARK on frozen donors. After IDLE_WINDOW  AI [193] (Alex): NACK_TIMEOUT (30K), was IDLE_WINDOW (50K)
    blte r6, r4, CLONE_DRAIN_GIVEUP, false #   (50K) cycles: clear LOCAL_QUEUE_FLUSHING and resume (the request is kept for a later try).
    jmp r13, CLONE_QUIET_CHECK           # r6 = 0 once no context holds a ray and the local queue is empty
#AI[285]bne r6, r14, CLONE_DRAIN_WAIT, true
    bne r6, r14, CLONE_DRAIN_WAIT, false  # AI [285] (Alex): hint true -> false (taken 2.9% of 46613, Y36 6-18M)
    getowner                             # quick now: the other contexts sit in yield loops
    add r9, r14, 1                       # r9 = 1: we own the core
    jmp r13, CLONE_SAFE_CHECK            # recheck with the core stopped
    lw r3, RAY_QUEUE_HIGH                # leave my old node's owner list (same writer lock as initialize_core)
    setmembits r3
    lw r3, RAY_QUEUE_LOW
    add r4, r3, 12
    atomadd_d r6, r4, 1                  # my ticket
CLONE_TICKET_WAIT:
    lw_d r7, r3, 16
#AI[218]     bne r7, r6, CLONE_TICKET_WAIT, true
#AI[285]beq r7, r6, CLONE_TICKET_WAIT_GOT, true   # AI [218] (Alex): 3 switchctx between ticket reads (was a bare lw_d/bne spin: X15 24M stack-4 reads per 1M cyc)
    beq r7, r6, CLONE_TICKET_WAIT_GOT, false  # AI [285] (Alex): hint true -> false (taken 2.0% of 2317942, Y36 6-18M)
    jmp r13, RELAX                  # relax()
    beq r15, r15, CLONE_TICKET_WAIT, true
CLONE_TICKET_WAIT_GOT:
    add r4, r3, 20
    add r7, r14, -8192
    atomadd_d r8, r4, r7                 # writer: lock -= 8192
CLONE_WRITER_WAIT:
    lw_d r8, r4, 0
#AI[285]bne r8, r7, CLONE_WRITER_WAIT, true  # wait for readers to drain
    bne r8, r7, CLONE_WRITER_WAIT, false  # AI [285] (Alex): hint true -> false (taken 0.1% of 45276, Y36 6-18M)
    lw_d r9, r3, 24                      # owner_count
    lw r12, PARKED                       # AI [286] (Alex): a parked core already left this node: no owner checks
    bne r12, r14, CLONE_NOT_LAST, false
    lw r12, CLONE_MIN_OWNERS             # AI fix [72]: never leave a node with fewer owners than this (checked under the writer lock;
    blte r9, r12, CLONE_LAST_OWNER, false #   the registration-time check races when many owners of one node donate at once)
    add r12, r14, 1                      # AI [95]: the last owner leaves only with an empty DRAM queue. Checked under the writer lock;
    bne r9, r12, CLONE_NOT_LAST, true    #   senders push before taking the reader lock, so any later ray sees 0 owners -> emergency queue.
    lw_d r12, r3, 8
    bne r12, r14, CLONE_LAST_OWNER, false
CLONE_NOT_LAST:
    lw r12, CLONE_TGT                    # AI [162]: emergency target: pop only now (writer lock held, every check passed)
    srl r12, r12, 28
    add r13, r14, 1
#AI[285]bne r12, r13, CLONE_TGT_READY, true
    bne r12, r13, CLONE_TGT_READY, false  # AI [285] (Alex): hint true -> false (taken 5.6% of 45151, Y36 6-18M)
    jmp r13, EMERG_POP                   # r5 = q + 1, or 0 (uses r5-r8 and membits)
    lw r12, RAY_QUEUE_HIGH
    setmembits r12
#AI[285]beq r5, r14, CLONE_POP_EMPTY, false  # another core took the last entry: release and resume
    beq r5, r14, CLONE_POP_EMPTY, true  # AI [285] (Alex): hint false -> true (taken 95.1% of 42615, Y36 6-18M)
    add r5, r5, -1
    add r12, r14, 1
    sll r12, r12, 29
    or r12, r12, r5
    sw r12, CLONE_TGT                    # emergency node q in hand
CLONE_TGT_READY:
    add r10, r3, 28                      # core_slots
    srl r11, r15, 4                      # me
    lw r12, SLOT_IDX_HIGH                # AI [267] (Alex): my index is SLOT_IDX[me] (DRAM, stack 4), kept exact by every join, by main.rs
    setmembits r12                       #   for the startup owners, and by every swap below (written before the lock is released).
    lw r12, SLOT_IDX_LOW                 #   No search: the old CLONE_MY_SLOT cache went stale on every swap and was never set for
    sll r13, r11, 2                      #   startup owners, so most leaves scanned core_slots under the exclusive lock (Y21 6M:
    add r12, r12, r13                    #   1,469 cores queued on the 6338/5699 tickets).
    lw_d r12, r12, 0                     #   i
    lw r13, RAY_QUEUE_HIGH
    setmembits r13
    blte r9, r12, CLONE_SLOT_DONE, false #   i >= owner_count: I am not in the list (as the old search's not-found)
    sll r13, r12, 1
    add r13, r13, r10                    #   &core_slots[i]
    lhu_d r8, r13, 0
    bne r8, r11, CLONE_SLOT_DONE, false  #   not me: not in the list
CLONE_FOUND_SLOT:
    add r12, r9, -1
    sll r12, r12, 1
    add r12, r12, r10                    # last slot
    lhu_d r7, r12, 0                     # r7 = cores[count-1]
    sh_d r7, r13, 0                      # slots[i] = last
    sub r6, r13, r10
    srl r6, r6, 1                        # i
    lw r12, SLOT_IDX_HIGH                # AI [267] (Alex): SLOT_IDX[moved core] = i, before the writer lock is released
    setmembits r12
    lw r12, SLOT_IDX_LOW
    sll r8, r7, 2
    add r12, r12, r8
    sw_d r6, r12, 0
    lw r12, RAY_QUEUE_HIGH
    setmembits r12
    add r12, r3, 24
    atomadd_d r8, r12, -1                # owner_count--
    add r12, r3, 20
    atomadd_d r8, r12, 8192              # release the writer lock
    add r12, r3, 16
    atomadd_d r8, r12, 1                 # now_serving++
    beq r15, r15, CLONE_SLOT_RELEASED, true   # AI [267]: no SLOT_UPD flit any more (the [184] mailbox 36/37 update)
CLONE_LAST_OWNER:                        # AI fix [72]: abort the donation: release the lock, resume, and allow re-registering later
    and r14, r14, 0
    sw r14, PREVIOUSLY_IDLE              # (AI [162]: its idle-tree entry goes stale; a recruit probe gets a NACK)
CLONE_POP_EMPTY:
    add r12, r3, 20
    atomadd_d r8, r12, 8192              # release the writer lock
    add r12, r3, 16
    atomadd_d r8, r12, 1                 # now_serving++
    add r9, r14, 1                       # we own the core
    beq r15, r15, CLONE_FAIL, true
CLONE_SLOT_DONE:
    add r12, r3, 20
    atomadd_d r8, r12, 8192              # release the writer lock
    add r12, r3, 16
    atomadd_d r8, r12, 1                 # now_serving++
CLONE_SLOT_RELEASED:                     # AI [184]
    lw r5, CLONE_TGT                     # AI [162]
    add r6, r14, 1                       # AI [286] (Alex): park target: park instead of rebooting
    sll r6, r6, 26
    beq r5, r6, RESERVE_PARK, false
    srl r6, r5, 30
#AI[285]beq r6, r14, CLONE_EMERG_BOOT, true
    beq r6, r14, CLONE_EMERG_BOOT, false  # AI [285] (Alex): hint true -> false (taken 45.3% of 4642, Y36 6-18M)
    and r6, r5, 0xF                      # recruit: ACK the requester (16 + its context), then copy its boot entry
    add r6, r6, 16
    srl r7, r5, 27                       # AI [244]: bit 27 = busy-tree pick: nobody waits for an ACK
    and r7, r7, 1
    srl r5, r5, 4
    and r5, r5, 0x1FFF                   # requester core id
    bne r7, r14, CSR_NOACK, true
    sll r7, r5, 6
    or r7, r7, r6
    lw r6, RECRUIT_ACK
    sendflit r6, r7
CSR_NOACK:
    lw r3, EMERGENCY_QUEUE_HIGH          # stack 0: boot table (20000 + core*8), CLONE_SRC, emergency templates
    setmembits r3
    beq r15, r15, CLONE_COPY_CORE, true
CLONE_EMERG_BOOT:
    lw r3, EMERGENCY_QUEUE_HIGH
    setmembits r3
    and r5, r5, 0xFFFF                   # AI [95]: emergency target: copy the node's boot template (main.rs, + q*8)
    sll r5, r5, 3
    lw r6, EMERG_TEMPLATE_LOW
    add r5, r5, r6
    beq r15, r15, CLONE_COPY_LOAD, true
CLONE_COPY_CORE:
    srl r8, r15, 4                       # AI [102]: CLONE_SRC[me] = requester + 1: my boot asks it for its geometry over the NoC
    sll r8, r8, 2
    lw r9, CLONE_SRC_LOW
    add r8, r8, r9
    add r9, r5, 1
    sw_d r9, r8, 0
    sll r5, r5, 3
    add r5, r5, 20000
CLONE_COPY_LOAD:
    lw_d r6, r5, 0                       # node_id (queue index)
    lw_d r7, r5, 4                       # is_branch | index
    add r9, r14, 1                       # AI [61]: mark the copied entry as a clone reboot (bit 30)
    sll r9, r9, 30
    or r7, r7, r9
    srl r8, r15, 4
    sll r8, r8, 3
    add r8, r8, 20000
    sw_d r6, r8, 0
    sw_d r7, r8, 4                       # I am now a copy of the requester's node
#AI[287]srl r9, r7, 31                       # AI [198b] (Alex): the node I copy is a branch node: count myself in the chip-wide branch count NOW,
#AI[287]beq r9, r14, CLONE_CNT_SKIP, true    #   before the reboot (was +1 at boot). A recruit's ACK has just gone out and the requester gives its
#AI[287]lw r9, BR_CNT_LOW                    #   reservation back on it, so counting here closes the gap that let X7 pass the cap (membits = stack 0)
#AI[287]atomadd_d r9, r9, 1
                                         # AI [287]: no branch count (see CLONE_SLOT_RELEASED)
CLONE_CNT_SKIP:
    intdis 32
    intdis 33
    intdis 34
    intdis 35
    intdis 36
    and r0, r0, 0                        # AI [58]: the bootloader's `and r0; setmembits r0` back-to-back reads a stale r0 (no forwarding
                                         #   into setmembits), so r0 must already be 0 when we jump there
    beq r15, r15, 0, true                # reboot through the bootloader (context 0 owns the core, all others parked)
CLONE_SAFE_CHECK:                        # link r13. Returns only if no ray is held anywhere on this core.
    and r6, r6, 0
    add r6, r6, RAY_ARRAY
    add r8, r14, 16
CLONE_SLOT_LOOP:
    lbu r7, r6, 63
    bne r7, r14, CLONE_FAIL, false       # some context holds an active ray (AI [162]: all aborts go through CLONE_FAIL)
    add r6, r6, 64
    add r8, r8, -1
    bne r8, r14, CLONE_SLOT_LOOP, true
    lw r7, RAY_QUEUE_CNT                 # leaf local SRAM ray queue count
    bne r7, r14, CLONE_FAIL, false
    lw r7, REQ_ACTIVE                    # AI [162]: a context waits for a recruit reply: never switch under it
    bne r7, r14, CLONE_FAIL, false
    jmp r15, r13
EMERG_POP:                               # AI [162] (was EMERG_CLAIM_TRY): link r13. r5 = q + 1 for a popped entry, else 0. Uses r5-r8.
    and r5, r5, 0
    lw r6, EMERGENCY_QUEUE_HIGH
    setmembits r6
    lw r6, EMERGENCY_QUEUE_LOW
    lw_d r7, r6, 8                       # peek count
    blte r7, r14, EMERG_POP_RET, true
    add r8, r6, 8
    atomadd_d r7, r8, -1                 # old count
    bgt r7, r14, EMERG_POP_TAKE, true
    atomadd_d r7, r8, 1                  # lost the race: undo
    beq r15, r15, EMERG_POP_RET, true
EMERG_POP_TAKE:
    atomadd_d r7, r6, 4                  # t = old head
    srl r5, r7, 2                        # AI [179]: r5 = expected seq = t / 4 + 1 mod 2^16 (r5 becomes q + 1 below)
    add r5, r5, 1
    sll r5, r5, 16
    srl r5, r5, 16
    and r7, r7, 0x7FFF                   # 8192 slots x 4 bytes
    add r7, r7, r6
    add r7, r7, 12                       # slot
EMERG_POP_WAIT:
    lhu_d r8, r7, 2                      # seq
    beq r8, r5, EMERG_POP_READY, true    # published
    jmp r8, RELAX_R8                # AI [179]: relax() = 3 switchctx
    beq r15, r15, EMERG_POP_WAIT, true
EMERG_POP_READY:
    add r8, r5, 8191                     # AI [179] (Alex): free the entry for the next lap: seq = s + 1 + 8191 = s + 8192
    lhu_d r5, r7, 0                      # q
    sh_d r8, r7, 2                       # 16-bit store of seq (after q is read)
    add r5, r5, 1
EMERG_POP_RET:
    jmp r15, r13
                                         # AI [232]: CLONE_NOT_IDLE removed (only the dead block above jumped here)
#AI[232] CLONE_NOT_IDLE:
#AI[232] sw r14, CLONE_IDLE_STREAK            # AI [59]: busy at this check: restart the streak
#AI[232] beq r15, r15, CLONE_HOOK_RET, true
RESERVE_PARK:                            # AI [286] (Alex): park. My node is left (owner list, and the branch count in the branch image);
    add r6, r14, 1                       #   LOCAL_QUEUE_FLUSHING stays 1, so the intake handler rejects late rays and every context waits
    sw r6, PARKED                        #   in FLUSH_PARK. Counted idle (PREVIOUSLY_IDLE, IDLE_CNT). Context 15 looks for busy entries
    sw r6, PREVIOUSLY_IDLE               #   (NL_PK_START) each window and context 0 polls the emergency queue from FLUSH_PARK; either
    sw r14, CLONE_TGT                    #   target then goes through the normal drain (nothing to drain) and reboot. PARKED is downloaded
    sw r14, CLONE_TAKEN                  #   data, so the reboot clears it.
    sw r14, CLONE_BUSY
    sw r14, NL_WANT_REQ
    lw r6, RAY_QUEUE_HIGH
    setmembits r6
    setctx 16                            # undo the getowner (as CLONE_FAIL)
    relinquish false
    beq r15, r15, FLUSH_PARK, true
CLONE_DRAIN_GIVEUP:                      # AI [63]: could not drain in time: resume
    and r9, r9, 0                        # AI [162]: before getowner
CLONE_FAIL:                              # AI [162]: every abort. r9 = 1 if this context owns the core. A recruit gets its NACK;
    and r14, r14, 0                      #   an emergency target was never popped, so nothing is lost.
    lw r6, PARKED                        # AI [286] (Alex): a parked core keeps LOCAL_QUEUE_FLUSHING (its contexts stay parked)
    bne r6, r14, CF_KEEP_FLUSH, false
    sw r14, LOCAL_QUEUE_FLUSHING         # AI [63]: end the drain
CF_KEEP_FLUSH:                           # AI [286]
    beq r9, r14, CLONE_FAIL_RES, true
    setctx 16                            # undo the getowner: make every context runnable again
    relinquish false
CLONE_FAIL_RES:
    lw r7, CLONE_TGT
    srl r6, r7, 30
    beq r6, r14, CLONE_FAIL_CLR, true
    jmp r13, RECRUIT_NACK_SEND
CLONE_FAIL_CLR:
    lw r7, CLONE_TGT                     # AI [211] (Alex): a failed switch to an ownerless node in hand (bit 29 | q) frees its flag so
    srl r6, r7, 29                       #   a sweep finds it again (it was lost before: flag left set, never on the emergency queue)
    add r8, r14, 1
    bne r6, r8, LCF_CLR, true
    setmembits r14
    lw r9, EMERG_FLAG_LOW
    sll r10, r7, 16
    srl r10, r10, 14                     # q * 4
    add r9, r9, r10
    sw_d r14, r9, 0
LCF_CLR:
    sw r14, CLONE_TGT
    sw r14, CLONE_TAKEN
    sw r14, CLONE_BUSY
    lw r6, PARKED                        # AI [286] (Alex): a parked core whose switch failed stays parked (and counted idle)
    beq r6, r14, CLONE_HOOK_RET2, true
    add r6, r14, 1
    sw r6, PREVIOUSLY_IDLE
    beq r15, r15, CLONE_HOOK_RET2, true
LSW_START:                               # AI [211] (Alex): leaf sweep. A leaf core whose node queue has stayed empty (and holds no ray)
    getclk r3                            #   for LSW_MIN looks (one per LSW_WINDOW) scans 16 nodes of the node table for an ownerless
    lw r4, LSW_NEXT                      #   node with >= 1 ray, claims its flag and switches to it (bit 29 | q target, as the branch
    bgt r4, r3, CLONE_HOOK_RET2, true    #   sweep). Its own queue is already quiet, so the drain passes at once. X10 37.2M: 90.7K rays
    lw r4, LSW_WINDOW                    #   in 3,223 ownerless leaf queues (82K in queues < 128 rays, never on the emergency queue)
    add r4, r3, r4                       #   while 1,669 of 1,933 leaf cores sat on empty queues; the branch sweep had stopped at 32M.
    sw r4, LSW_NEXT
    lw r4, TILE_QUEUE_HIGH               # AI [211b] (Alex): end of frame only: no sweep while the tile queue still holds tiles
    setmembits r4                        #   (X13a swept from boot: ~60K scans by 1M cycles while rays had not reached the leaves yet)
    lw r4, TILE_QUEUE_LOW
    lw_d r5, r4, 8                       # tiles waiting (same test as the branch sweep's TILE_EMPTY_SWEEP)
    bgt r5, r14, LSW_RESET, true         # the streak only counts looks after the tiles ran out
    jmp r13, CLONE_QUIET_CHECK           # r6 = 0: no ray held, local queue empty, no recruit pending (uses r6-r8)
    bne r6, r14, LSW_RESET, true
    lw r6, RAY_QUEUE_HIGH
    setmembits r6
    lw r6, RAY_QUEUE_LOW
    lw_d r7, r6, 8                       # my node's DRAM queue
    bgt r7, r14, LSW_RESET, true
    lw r7, LSW_STREAK
    add r7, r7, 1
    sw r7, LSW_STREAK
    lw r8, LSW_MIN
    bgt r8, r7, CLONE_HOOK_RET2, true    # not empty for long enough yet
    add r4, r14, CLONE_BUSY
    atomadd r4, r4, 1                    # the clone slot
    bne r4, r14, CLONE_HOOK_RET2, true
    setmembits r14                       # stack 0: cursor, node table, flags
    lw r4, LSW_CURSOR_LOW
    add r5, r14, 16
    atomadd_d r5, r4, r5                 # first node of my batch (the cursor the branch sweep uses)
    lw_d r6, r4, 4                       # node count (main.rs)
    blte r6, r14, LSW_NONE, true
    add r7, r14, 16
LSW_LOOP:
    mod r8, r5, r6                       # node q
    lw r9, LSW_NODE_TABLE_LOW
    sll r10, r8, 3
    add r9, r9, r10
    lw_d r11, r9, 0                      # its queue (high, low)
    lw_d r12, r9, 4
    setmembits r11
    lw_d r13, r12, 24                    # owners (branch nodes keep >= 1, so 0 = an ownerless leaf)
    bne r13, r14, LSW_NEXT_N, true
    lw_d r13, r12, 8                     # rays waiting
    blte r13, r14, LSW_NEXT_N, true
    setmembits r14
    lw r9, EMERG_FLAG_LOW
    sll r10, r8, 2
    add r9, r9, r10
    atomadd_d r13, r9, 1                 # its flag: mine only if it was 0 (not on the emergency queue, not in anyone's hand)
    bne r13, r14, LSW_NEXT_N, true
    sw r14, LSW_STREAK
    add r9, r14, 1
    sll r9, r9, 29
    or r9, r9, r8
    sw r9, CLONE_TGT                     # ownerless node q in hand
    sw r9, CLONE_TAKEN                   # mine (context 15 never times bit 28/29 targets out)
    beq r15, r15, CLONE_HAVE_TARGET, true
LSW_NEXT_N:
    setmembits r14
    add r5, r5, 1
    add r7, r7, -1
    bne r7, r14, LSW_LOOP, true
LSW_NONE:
    sw r14, CLONE_BUSY
    beq r15, r15, CLONE_HOOK_RET2, true
LSW_RESET:
    sw r14, LSW_STREAK
    beq r15, r15, CLONE_HOOK_RET2, true
CLONE_QUIET_CHECK:                       # AI [63]: link r13. r6 = 0 if no context holds a ray and the local queue is empty, else 1
    and r6, r6, 0
    add r6, r6, RAY_ARRAY
    add r8, r14, 16
CLONE_QUIET_LOOP:
    lbu r7, r6, 63
    bne r7, r14, CLONE_QUIET_BUSY, false
    add r6, r6, 64
    add r8, r8, -1
    bne r8, r14, CLONE_QUIET_LOOP, true
    lw r7, RAY_QUEUE_CNT
    bne r7, r14, CLONE_QUIET_BUSY, false
    lw r7, REQ_ACTIVE                    # AI [162]
    bne r7, r14, CLONE_QUIET_BUSY, false
    and r6, r6, 0
    jmp r15, r13
CLONE_QUIET_BUSY:
    add r6, r14, 1
    jmp r15, r13
CLONE_HOOK_RET:                          # AI [162]: the [97] give-back is gone: an emergency target is popped only once the switch is certain
CLONE_HOOK_RET2:
    and r14, r14, 0
    jmp r15, r2
# CLONE_REQUEST: busy side. Link r8. Uses r9-r14 only (r14 returns 0); restores membits to RAY_QUEUE_HIGH.
CLONE_REQUEST:
    and r14, r14, 0
    lw r9, PARKED                        # AI [286] (Alex): a parked core, or one about to park (CLONE_TGT = 1 << 26), never posts
    bne r9, r14, CLONE_REQ_RET2, false
    lw r9, CLONE_TGT
    srl r9, r9, 26
    add r10, r14, 1
    beq r9, r10, CLONE_REQ_RET2, false
    add r9, r14, REQ_ACTIVE
    atomadd r9, r9, 1
    bne r9, r14, CLONE_REQ_RET2, false   # another context of this core is posting
    getclk r12                           # AI [244] (Alex): busy tree. A busy core posts itself (one entry per post; every busy owner
    lw r11, CLONE_NEXT_REQ               #   may post) into its region's ring; idle cores take the entries (NL_PK_*). No probes, no NACKs,
    bgt r11, r12, CLONE_REQ_RET, false  #   no branch-core cap. Per-core cooldown as before.   AI [285] (Alex): hint true -> false (taken 44.6% of 35353, Y36 6-18M)
    lw r11, PUSH_WAIT                    # AI [244] (Alex) rule 2: 4 or more of my contexts are stuck pushing downstream: the bottleneck
    add r10, r14, 3                      #   is that node, not mine, so do not post ([244h]: was 8)
    bgt r11, r10, CLONE_REQ_RET, false  # AI [285] (Alex): hint true -> false (taken 1.3% of 19603, Y36 6-18M)
    lw r11, CLONE_REQ_COOLDOWN
    add r12, r12, r11
    sw r12, CLONE_NEXT_REQ
#AI[364]    jmp r13, MY_IDLE_LEAF                # r9 = my region's ring (uses r10-r12)
    jmp r13, NODE_RING                   # AI [364] (Alex): r9 = the busy ring on my node's home stack (its ray queue's stack; uses r10-r12)
    jmp r13, IDLE_LEAF_ADDR              # membits + r10 = ring base
    lw_d r11, r10, 8
#AI[364]    add r12, r14, 768
    add r12, r14, 3072                   # AI [364]: rings 4x bigger (4096 entries)
    bgt r11, r12, CLONE_REQ_RET, false  # ring nearly full (nobody is taking entries): skip   AI [285] (Alex): hint true -> false (taken 0.0% of 19347, Y36 6-18M)
    setmembits r14                       # AI [278] (Alex): one outstanding post per core: POSTED[me] (stack 0, + core*4)
    srl r9, r15, 4
    sll r9, r9, 2
    lw r10, POSTED_LOW
    add r9, r9, r10
    lw_d r10, r9, 0
    bne r10, r14, CLONE_REQ_RET, false  #   an entry of mine is still on a ring: no post   AI [285] (Alex): hint true -> false (taken 0.0% of 19347, Y36 6-18M)
    add r10, r14, 1
    sw_d r10, r9, 0                      #   set before publishing, so the taker's clear always lands after it
#AI[364]    jmp r13, MY_IDLE_LEAF                #   back to my ring: r9 = ring (uses r10-r12)
    jmp r13, NODE_RING                   # AI [364]: back to my node's home-stack ring
    jmp r13, IDLE_LEAF_ADDR              #   membits + r10 = ring base
    add r9, r10, 4
    atomadd_d r11, r9, 4                 # tail ticket
    srl r12, r11, 2
    sll r12, r12, 16
    srl r12, r12, 16                     # s
#AI[364]    and r11, r11, 0xFFF
    and r11, r11, 0x3FFF                 # AI [364]: 4096 slots of 4 B
    add r11, r11, r10
    add r11, r11, 20                     # my slot
CR_POST_WAIT:
    lhu_d r9, r11, 2
    beq r9, r12, CR_POST_MINE, true
    jmp r13, RELAX                  # relax()
    beq r15, r15, CR_POST_WAIT, true
CR_POST_MINE:
    add r12, r12, 1
    sll r12, r12, 16
    srl r9, r15, 4
    or r12, r12, r9
    sw_d r12, r11, 0                     # slot = core | (s + 1) << 16
    add r9, r10, 8
    atomadd_d r12, r9, 1                 # count++
CLONE_REQ_RET:
    and r14, r14, 0
    sw r14, REQ_ACTIVE
CLONE_REQ_RET2:
    lw r9, RAY_QUEUE_HIGH
    setmembits r9
    and r14, r14, 0
    jmp r15, r8
NL_TICK:                                 # AI [198] (Alex): node-load controller on context 15 (link r2; uses r4-r14; returns r3 = r14 = 0).
    and r14, r14, 0                      #   Once per NL_SAMPLE_INT cycles: keep IDLE_CNT in step with my idle flag, then one decision
    getclk r5                            #   (the rules are at NL_IC_OK).
    lw r4, NL_NEXT
    bne r4, r14, NL_HAVE_NEXT, true
    srl r4, r15, 4
    mul r4, r4, 7                        # first call: spread the sampling phase over the chip by core id
    and r4, r4, 0x3FFF
    add r4, r5, r4
    sw r4, NL_NEXT
NL_HAVE_NEXT:
    bgt r4, r5, NL_RET, false  # AI [285] (Alex): hint true -> false (taken 0.5% of 699232, Y36 6-18M)
    lw r6, NL_SAMPLE_INT
    add r4, r4, r6
    bgt r4, r5, NL_NEXT_OK, true
    add r4, r5, r6                       # fell behind (long handler): restart the period from now
NL_NEXT_OK:
    sw r4, NL_NEXT
    lw r5, PREVIOUSLY_IDLE               # AI [219] (Alex): keep the chip-wide idle-core count (IDLE_CNT = BR_CNT_LOW + 4, stack 0) in step
    lw r7, 57212                         # AI [295]: 56 KB SRAM: top-of-SRAM slot moved down 8192 (was 65404)
    beq r5, r7, NL_IC_OK, true           #   branch images and not downloaded, so it survives clone reboots and role changes)
    sw r5, 57212                         # AI [295]: 56 KB SRAM: top-of-SRAM slot moved down 8192 (was 65404)
    sub r5, r5, r7                       # +1 registered, -1 unregistered / popped / rebooted
    lw r7, BR_CNT_LOW
    add r7, r7, 4
    setmembits r14                       # stack 0 (r14 = 0)
    atomadd_d r8, r7, r5
NL_IC_OK:                                # AI (Alex: [231] [233] [244] [246] [286]): one decision per NL_SAMPLE_INT (50K) on context 15:
                                         #   1. parked: only look for a busy entry (NL_PK_START) ([286]).
                                         #   2. reserve: with fewer than 400 idle cores chip-wide, an eligible core may park (below) ([286]).
                                         #   3. backlog: a DRAM backlog over 128 rays asks for help with the [244g] need probability ([246]).
                                         #   4. idle (an idle core never asks, [233]): my DRAM queue empty and fewer than 3 forward requests this
                                         #      window -> idle (PREVIOUSLY_IDLE) and look for busy entries nearest-first (guards: past CLONE_WARMUP,
                                         #      1000 rays completed, no context stuck pushing). Otherwise unregister.
                                         #   The other busy triggers (3 full pulls / 50K, 3 rejects / 75K) are event-driven (pull path, reject handler).
    lw r7, 57208                         # AI [366] (Alex): BR_CNT upkeep (see the branch firmware): a core counted as a branch
    beq r7, r14, NL_BC_OK, true          #   core (SRAM 57208 = 1) that now runs the leaf image takes itself off once
    sw r14, 57208
    lw r7, BR_CNT_LOW
    setmembits r14                       # stack 0 (r14 = 0)
    atomadd_d r8, r7, -1
NL_BC_OK:
    lw r8, FWD_CNT                       # this window's counters, then start the next window
    sw r14, FWD_CNT
    lw r10, CLONE_TGT
    bne r10, r14, NL_RET, false  # a clone target is pending: decide later   AI [285] (Alex): hint true -> false (taken 0.1% of 695400, Y36 6-18M)
    lw r6, RAY_QUEUE_HIGH
    setmembits r6
    lw r6, RAY_QUEUE_LOW
    lw_d r7, r6, 24                      # owners of my node
    lw_d r4, r6, 8                       # rays waiting in my DRAM queue
    getclk r12                           # rand16 = (clk ^ (r15 << 7)), ^= >> 11 (as [B4])
    sll r11, r15, 7
    xor r12, r12, r11
    srl r11, r12, 11
    xor r12, r12, r11
    sll r12, r12, 16
    srl r12, r12, 16
    lw r9, PARKED                        # AI [286] (Alex): reserve. A parked core only looks for a busy entry (NL_PK_START)
    bne r9, r14, NL_PK_START, false
    add r9, r14, 128                     # AI [286] (Alex): keep ~400 idle cores in reserve. With fewer than 400 idle chip-wide, an
    bgt r4, r9, RSV_DONE, true           #   eligible core flushes and parks (leaves its node, takes no rays) until a busy entry or an
    add r9, r14, 2                       #   ownerless queue takes it. Eligible: my node has <= 128 rays waiting and 3+ owners, no context
    blte r7, r9, RSV_DONE, true          #   stuck pushing, not already idle, no post of mine outstanding or on its way, past warm-up /
    lw r9, PUSH_WAIT                     #   residency. p = max(400 - idle, 0) / 65536 per core per window (rand16 < 400 - idle): ~1/164
    bne r9, r14, RSV_DONE, true          #   at an empty reserve, ~50 cores per window. Y36 26-34M: idle hit 0, the root kept 2,454 owners
    lw r9, PREVIOUSLY_IDLE               #   (their contexts stuck pushing into the full 2444 / 2064 / 1674 rings, so none could go idle)
    bne r9, r14, RSV_DONE, true          #   and the jammed nodes' posts sat unclaimed with nobody idle to take them.
    lw r9, REQ_ACTIVE
    bne r9, r14, RSV_DONE, true
    lw r9, NL_WANT_REQ
    bne r9, r14, RSV_DONE, true
    lw r9, CLONE_WARMUP_DONE
    beq r9, r14, RSV_DONE, true
    getclk r9
    lw r11, CLONE_WARMUP
    blte r9, r11, RSV_DONE, true
    setmembits r14                       #   stack 0: IDLE_CNT (BR_CNT_LOW + 4) and POSTED[me]
    lw r10, BR_CNT_LOW
    lw_d r11, r10, 4                     #   idle cores chip-wide (registered idle + parked)
    srl r9, r15, 4
    sll r9, r9, 2
    lw r10, POSTED_LOW
    add r9, r9, r10
    lw_d r9, r9, 0                       #   POSTED[me]
    lw r10, RAY_QUEUE_HIGH
    setmembits r10
    bne r9, r14, RSV_DONE, true          #   an entry of mine is on a busy ring
    add r9, r14, 400
    sub r9, r9, r11                      #   d = 400 - idle
#AI[367]    blte r9, r12, RSV_DONE, true         #   rand16 >= d (also d <= 0): stay
    blte r9, r14, RSV_DONE, true         # AI [367] (Alex): d <= 0: stay (checked first so the shift below sees d > 0)
    lw r10, RAY_QUEUE_HIGH               # AI [367] (Alex): a core whose node is on its own stack parks with 1/4 the probability
    sll r10, r10, 1                      #   (d / 4), so the owners that leave first are the ones on other stacks.
    srl r11, r6, 31                      #   node stack = 2 * high + (low >> 31) (r6 = RAY_QUEUE_LOW)
    or r10, r10, r11
    srl r11, r15, 16                     #   my stack = (core >> 12) * 4 + ((core >> 5) & 3) (core = r15 >> 4)
    sll r11, r11, 2
    sub r10, r10, r11                    #   node stack - 4 * (core >> 12)
    srl r11, r15, 9
    and r11, r11, 3
#AI[372]    bne r10, r11, RSV_ROLL, true         #   not my stack: full probability
    beq r10, r11, RSV_ROLL, true         # AI [372] (Alex): my stack: d (the old probability)
#AI[372]    srl r9, r9, 2                        #   my stack: d / 4
    sll r9, r9, 2                        # AI [372] (Alex): not my stack: 4 * d (4x the old probability; d <= 400 so 4d <= 1600 of 65536)
RSV_ROLL:
    blte r9, r12, RSV_DONE, true         #   rand16 >= d: stay
    add r9, r14, CLONE_BUSY              # AI [290] (Alex): take the clone slot like every other CLONE_TGT writer. The park wrote its
    atomadd r9, r9, 1                    #   target without it, over a sweep's (bit 29 | q) or a recruit target, leaking that node's
    bne r9, r14, RSV_DONE, true          #   emergency flag. RESERVE_PARK / CLONE_FAIL give the slot back.
    add r9, r14, 1
    sll r9, r9, 26
    sw r9, CLONE_TGT                     #   park target (1 << 26): context 0 drains, leaves my node and parks (RESERVE_PARK)
    sw r14, CLONE_TAKEN
    beq r15, r15, NL_UNREG, true
RSV_DONE:
    lw_d r10, r6, 4                      # AI [246] (Alex): busy from the tick too. Y12 4M: leaf 6466 (1 owner, 3K rays in its DRAM queue,
    lw_d r11, r6, 0                      #   2.7K contexts waiting) never posted: NoC-delivered rays kept its local queue full, so it never
    sub r10, r10, r11                    #   pulled from DRAM (full-pull rule) and rarely rejected (reject rule). Every 50K, a DRAM backlog
    add r11, r14, 8192                   #   (tail - head) > 128 rays asks with the [244g] need probability (owners * rand12 < backlog
    blte r10, r11, NL_BK_DONE, true      #   bytes); a worker posts via NL_WANT_REQ -> CLONE_REQUEST (rule 2 and the cooldown apply).
    srl r11, r12, 4                      #   rand12 (r12 = rand16 stays for the rules below)
    mul r11, r11, r7                     #   owners * rand12 (r7 = owners)
    bgt r11, r10, NL_BK_DONE, false  # AI [285] (Alex): hint true -> false (taken 32.9% of 4733, Y36 6-18M)
    add r11, r14, 1
    sw r11, NL_WANT_REQ
NL_BK_DONE:
                                         # AI [233] (Alex): the idle test now comes FIRST and an idle core never asks. In [231] the >800
                                         #   growth ask ran first for every core, so idle cores with empty nodes recruited idle cores into
                                         #   those nodes and dropped their own idle registration (Y1: ~21K requests by 3M, ~1,750 leaf cores
                                         #   idle, too few spawners).
    bgt r4, r14, NL_Y1_GROW, false  # rays waiting in my DRAM queue: not idle   AI [285] (Alex): hint true -> false (taken 11.2% of 694983, Y36 6-18M)
    add r10, r14, 2                      # AI [Y34] (Alex): Y16r leaf idle rule: idle below 3 forwards per window ([262] reverted)
                                         #   2,742 non-idle leaf cores failed only this test; the 5699/6338 owners got a median ~5 per window.
    bgt r8, r10, NL_Y1_GROW, true        # 3 or more forward requests this window: not idle
    beq r15, r15, NL_Y1_IDLE, true       # idle: register (below); never ask
NL_Y1_GROW:                              # working core: not idle
    beq r15, r15, NL_UNREG, true         # AI [244] (Alex): the [231] >800-idle growth ask is removed: a working core is just not idle
NL_Y1_IDLE:
    getclk r5
    lw r4, CLONE_WARMUP
    blte r5, r4, NL_RET, false  # [84] warm-up, [100] residency after a clone boot, [192] 500K after a NACK   AI [285] (Alex): hint true -> false (taken 16.5% of 100925, Y36 6-18M)
    lw r4, CLONE_WARMUP_DONE
    bne r4, r14, NL_WARM, true
    lw r6, RAYS_COMPLETED_HIGH           # [136]: no registration before 1000 rays have completed
    setmembits r6
    lw r6, RAYS_COMPLETED_LOW
    lw_d r6, r6, 0
    add r4, r14, 1000
    bgt r4, r6, NL_RET, false  # AI [285] (Alex): hint true -> false (taken 0.0% of 18, Y36 6-18M)
    add r4, r14, 1
    sw r4, CLONE_WARMUP_DONE
NL_WARM:
    lw r5, PUSH_WAIT                     # AI [244d]: a core with contexts stuck pushing (holding tickets) cannot drain, so it is
    bne r5, r14, NL_UNREG, false  #   not idle: Y11 2M had 727 cores holding a picked busy entry they could not act on (714 with   AI [285] (Alex): hint true -> false (taken 0.1% of 84293, Y36 6-18M)
                                         #   9-12 contexts pushing); the entry was lost when context 15 timed the target out.
    add r5, r14, 1
    sw r5, PREVIOUSLY_IDLE               # AI [244]: idle (counted in IDLE_CNT); there is no idle-tree entry any more
NL_PK_START:                             # AI [244] (Alex): busy tree. An idle core no longer waits on an idle tree: it looks for busy
    add r4, r14, CLONE_BUSY              #   cores (who post themselves, CLONE_REQUEST) nearest-first, takes one entry, and becomes a copy
    atomadd r4, r4, 1                    #   of that core's node (recruit target with no reply, bit 27; the busy core is the NoC donor).
    bne r4, r14, NL_RET, false  # the clone slot is taken (an emergency claim): look again next window   AI [285] (Alex): hint true -> false (taken 0.1% of 84202, Y36 6-18M)
    jmp r13, MY_IDLE_LEAF                # r9 = my region's ring (uses r10-r12)
#AI[367]    add r5, r9, 0
    sll r5, r9, 3                        # AI [367] (Alex): r5 = my ring t * 8 = my row of PK_ORDER
    and r4, r4, 0                        # k
NL_PK_LOOP:                              # ring (mine XOR k), k = 0..31: own region, then the sibling subtree at each level up
#AI[364]    add r10, r14, 32
    add r10, r14, 8                      # AI [364] (Alex): one ring per stack: k = 0..7 (mine XOR k, same tree order as before)
    beq r4, r10, NL_PK_NONE, false
#AI[367]    xor r9, r4, r5
    add r9, r4, r5                       # AI [367] (Alex): k-th nearest ring to my stack by stack-network hops (exact mesh
    lbu r9, r9, PK_ORDER                 #   distance; mine XOR k put some 1-hop stacks after 2-hop ones)
    jmp r13, IDLE_LEAF_ADDR              # membits + r10 = ring base
    lw_d r11, r10, 8                     # busy entries waiting there
    blte r11, r14, NL_PK_NEXT, true
    add r12, r10, 8
    atomadd_d r11, r12, -1
    bgt r11, r14, NL_PK_CLAIM, true
    atomadd_d r11, r12, 1                # lost the race: undo
    beq r15, r15, NL_PK_NEXT, true
NL_PK_CLAIM:
    atomadd_d r11, r10, 4                # t = old head
    srl r9, r11, 2                       # expected seq = t / 4 + 1 mod 2^16
    add r9, r9, 1
    sll r9, r9, 16
    srl r9, r9, 16
#AI[364]    and r11, r11, 0xFFF
    and r11, r11, 0x3FFF                 # AI [364]: 4096 slots of 4 B
    add r11, r11, r10
    add r11, r11, 20                     # slot
NL_PK_WAIT:
    lhu_d r12, r11, 2
    beq r12, r9, NL_PK_READY, true       # published
    jmp r13, RELAX                  # relax()
    beq r15, r15, NL_PK_WAIT, true
NL_PK_READY:
    lhu_d r12, r11, 0                    # busy core id
#AI[364]    add r9, r9, 1023                     # free the entry for the next lap: seq = s + 1024
    add r9, r9, 4095                     # AI [364]: free the entry for the next lap: seq = s + 4096
    sh_d r9, r11, 2
    srl r11, r12, 15                     # AI [249]: bit 15 = a spawner-growth entry (its node has no backlog by design)
    and r12, r12, 0x1FFF
NL_PK_CAPOK:
    setmembits r14                       # AI [282] (Alex): POSTED is on stack 0. The [281] block that was commented out for Y34 held the only
                                         #   setmembits r14 on this path, so the clear below went to the ring's stack and POSTED[poster] stayed 1
                                         #   (Y34 6M: 2,102 cores stuck, unable to post again; Y29 had the cap block, so no leak)
    sll r9, r12, 2                       # AI [278] (Alex): one outstanding post per core. The entry is consumed (taken or dropped):
    lw r13, POSTED_LOW                   #   POSTED[poster] = 0 (stack 0, + core*4) so the poster may post again
    add r9, r9, r13
    sw_d r14, r9, 0
    srl r13, r15, 4
    beq r12, r13, NL_PK_LOOP, false  # my own old entry: drop it and look again   AI [285] (Alex): hint true -> false (taken 0.0% of 37970, Y36 6-18M)
    bne r11, r14, NL_PK_GO, false  # AI [249]: spawner-growth entry: no backlog check ([247] dropped them all: Y14 ramp)   AI [285] (Alex): hint true -> false (taken 0.2% of 37970, Y36 6-18M)
    sll r13, r12, 3                      # AI [392] (Alex): r13 = the busy core's boot-table word 1 bit 31 (its node is a branch
    add r13, r13, 20000                  #   node, kept by CLONE_COPY_LOAD); a branch node's receiver ring (RECV_QUEUE_OFF 32612) counts
    setmembits r14                       #   too: the check read only the main ring, so a branch node backed up on rays back from its
    lw_d r13, r13, 4                     #   leaves looked idle and every taker dropped its posts (Y78 q262 15-20M: main 0-3 rays, receiver
    srl r13, r13, 31                     #   1.7K-4.8K, owners stuck at ~48).
                                         # AI [247] (Alex): check before switching. The entry may be stale (Y13 4M: 4,546 owners on
    sll r9, r12, 3                       #   leaf 6338 with 2 rays queued; 2,546 recruits still joining it): read the busy core's node now
    add r9, r9, 20000                    #   (boot table 20000 + core*8 on stack 0: word 0 = queue index q)
    lw_d r9, r9, 0
    sll r9, r9, 3
    lw r10, LSW_NODE_TABLE_LOW
    add r9, r9, r10                      #   node table + q*8: queue (high, low)
    lw_d r10, r9, 0
    lw_d r11, r9, 4
    setmembits r10
    lw_d r9, r11, 4                      #   tail
    lw_d r10, r11, 0                     #   head
    sub r9, r9, r10                      #   backlog bytes
    beq r13, r14, PKG_BL_DONE, true      # AI [392]: leaf node: no receiver ring
    add r11, r11, 32612                  #   receiver ring
    lw_d r10, r11, 4                     #   tail
    lw_d r11, r11, 0                     #   head
    sub r10, r10, r11
    add r9, r9, r10                      #   main + receiver backlog bytes
PKG_BL_DONE:
    add r10, r14, 8192
    blte r9, r10, NL_PK_LOOP, true       #   128 rays or fewer now: not busy any more, drop the entry and look again
NL_PK_GO:
    sll r12, r12, 4
    add r9, r14, 9
    sll r9, r9, 27                       # bit 30 (recruit target) | bit 27 (no ACK / NACK to send)
    or r12, r12, r9
    sw r12, CLONE_TGT                    # context 0 drains and switches (CLONE_IDLE_HOOK), as for an accepted recruit
    getclk r9
    sw r9, CLONE_TGT_TIME
    sw r14, CLONE_TAKEN
    sw r14, PREVIOUSLY_IDLE              # leaving: no longer idle
    beq r15, r15, NL_RET, true
NL_PK_NEXT:
    add r4, r4, 1
#AI[364]    beq r15, r15, NL_PK_LOOP, true
    add r10, r14, 1                      # AI [364] (Alex): my own stack's ring had nothing to take: look at the other 7
    bne r4, r10, NL_PK_LOOP, true        #   stacks' rings only with p = 1/3 (once per look, rand12 < 1365); otherwise wait for
    getclk r12                           #   the next window. rand12 as in the pull-post rule: (clk ^ (r15 << 7)), ^= >> 11
    sll r13, r15, 7
    xor r12, r12, r13
    srl r13, r12, 11
    xor r12, r12, r13
    and r12, r12, 0xFFF
    add r10, r14, 1365
    bgt r10, r12, NL_PK_LOOP, true
    beq r15, r15, NL_PK_NONE, true
NL_PK_NONE:
    sw r14, CLONE_BUSY                   # nothing to take: free the clone slot, stay idle, look again next window
    beq r15, r15, NL_RET, true
NL_UNREG:
    and r14, r14, 0                      # filler: keeps the image size ([237])
    sw r14, PREVIOUSLY_IDLE              # AI [244]: not idle this window: drop the idle flag (nothing is registered anywhere)
NL_RET:
    and r3, r3, 0
    and r14, r14, 0
    jmp r15, r2
#AI[364]MY_IDLE_LEAF:                            # AI [162]: link r13. r9 = my 16x16 region's idle-tree leaf (bits rx0 ry0 rx1 ry1 rx2). Uses r10-r12.
#AI[364]    srl r9, r15, 4                       # core id = y * 128 + x
#AI[364]    and r10, r9, 127
#AI[364]    srl r10, r10, 4                      # rx = x >> 4 (0-7)
#AI[364]    srl r11, r9, 11                      # ry = y >> 4 (0-3)
#AI[364]    and r9, r10, 1
#AI[364]    and r12, r11, 1
#AI[364]    sll r12, r12, 1
#AI[364]    or r9, r9, r12
#AI[364]    and r12, r10, 2
#AI[364]    sll r12, r12, 1
#AI[364]    or r9, r9, r12
#AI[364]    and r12, r11, 2
#AI[364]    sll r12, r12, 2
#AI[364]    or r9, r9, r12
#AI[364]    and r12, r10, 4
#AI[364]    sll r12, r12, 2
#AI[364]    or r9, r9, r12
#AI[364]    jmp r15, r13
MY_IDLE_LEAF:                            # AI [364] (Alex): link r13. r9 = my own stack's busy ring t (one ring per stack). Uses r10-r11.
    srl r9, r15, 4                       #   t bits (rx1, ry1, rx2) in the old tree order, so mine XOR k is nearest-first as before
    and r10, r9, 127                     #   x
    srl r11, r9, 12                      #   ry1 = y >> 5 (core id = y * 128 + x)
    srl r10, r10, 5                      #   x >> 5 = rx1 + 2 * rx2
    and r9, r10, 1                       #   t bit 0 = rx1
    sll r11, r11, 1
    or r9, r9, r11                       #   t bit 1 = ry1
    and r10, r10, 2
    sll r10, r10, 1
    or r9, r9, r10                       #   t bit 2 = rx2
    jmp r15, r13
#AI[364]IDLE_LEAF_ADDR:                          # AI [162]: link r13. r9 = leaf -> membits + r10 = its queue base. Uses r11-r12.
#AI[364]    srl r10, r9, 3                       #   the queue lives on its region's stack: 4*ry1 + 2*rx2 + rx1
#AI[364]    and r10, r10, 1
#AI[364]    sll r10, r10, 1
#AI[364]    srl r11, r9, 4
#AI[364]    and r11, r11, 1
#AI[364]    or r10, r10, r11                     # high = stack >> 1 = 2*ry1 + rx2
#AI[364]    setmembits r10
#AI[364]    srl r11, r9, 2
#AI[364]    and r11, r11, 1
#AI[364]    sll r11, r11, 31                     # bit 31 = stack & 1 = rx1
#AI[364]    lw r10, IDLE_TREE_BASE
#AI[364]    or r10, r10, r11
#AI[364]    sll r12, r9, 13                      # 8 KB per leaf queue
#AI[364]    add r10, r10, r12
#AI[364]    jmp r15, r13
IDLE_LEAF_ADDR:                          # AI [364] (Alex): link r13. r9 = ring t -> membits + r10 = its base. Uses r11-r12.
    and r10, r9, 2                       #   ring t lives on stack 4*ry1 + 2*rx2 + rx1 (t bits: rx1, ry1, rx2)
    srl r11, r9, 2
    or r10, r10, r11                     #   high = stack >> 1 = 2*ry1 + rx2
    setmembits r10
    and r11, r9, 1
    sll r11, r11, 31                     #   bit 31 = stack & 1 = rx1
    lw r10, IDLE_TREE_BASE
    or r10, r10, r11
    sll r12, r9, 15                      #   32 KB per ring (20 B header + 4096 slots of 4 B)
    add r10, r10, r12
    jmp r15, r13
NODE_RING:                               # AI [364] (Alex): link r13. r9 = ring t of my node's home stack (its DRAM ray queue: stack =
    lw r10, RAY_QUEUE_HIGH               #   2 * high + (low >> 31) = 4*ry1 + 2*rx2 + rx1). Uses r10-r11.
    lw r11, RAY_QUEUE_LOW
    srl r9, r11, 31                      #   t bit 0 = rx1 = stack & 1
    and r11, r10, 2                      #   t bit 1 = ry1 = stack >> 2
    or r9, r9, r11
    and r10, r10, 1
    sll r10, r10, 2                      #   t bit 2 = rx2 = (stack >> 1) & 1
    or r9, r9, r10
    jmp r15, r13
PK_ORDER:                                # AI [367] (Alex): busy-ring scan order, row t (my ring) = the 8 rings by stack-network hops
                                         #   from ring t's stack (4 x 2 mesh, stack = 4y + x; ties: smaller t XOR u first), 1 byte each.
.data 50462976   # ring 0: 0 1 2 3 (stacks 0 1 4 5, hops 0 1 1 2)
.data 117835012   # ring 0: 4 5 6 7 (stacks 2 3 6 7, hops 2 3 3 4)
.data 67305473   # ring 1: 1 0 3 4 (stacks 1 0 5 2, hops 0 1 1 1)
.data 117835010   # ring 1: 2 5 6 7 (stacks 4 3 6 7, hops 2 2 2 3)
.data 16777986   # ring 2: 2 3 0 1 (stacks 4 5 0 1, hops 0 1 1 2)
.data 84150022   # ring 2: 6 7 4 5 (stacks 6 7 2 3, hops 2 3 3 4)
.data 100729347   # ring 3: 3 2 1 6 (stacks 5 4 1 6, hops 0 1 1 1)
.data 84150016   # ring 3: 0 7 4 5 (stacks 0 7 2 3, hops 2 2 2 3)
.data 17171716   # ring 4: 4 5 6 1 (stacks 2 3 6 1, hops 0 1 1 1)
.data 33751047   # ring 4: 7 0 3 2 (stacks 7 0 5 4, hops 2 2 2 3)
.data 101123077   # ring 5: 5 4 7 6 (stacks 3 2 7 6, hops 0 1 1 2)
.data 33751041   # ring 5: 1 0 3 2 (stacks 1 0 5 4, hops 2 3 3 4)
.data 50595590   # ring 6: 6 7 4 3 (stacks 6 7 2 5, hops 0 1 1 1)
.data 66053   # ring 6: 5 2 1 0 (stacks 3 4 1 0, hops 2 2 2 3)
.data 67438087   # ring 7: 7 6 5 4 (stacks 7 6 3 2, hops 0 1 1 2)
.data 66051   # ring 7: 3 2 1 0 (stacks 5 4 1 0, hops 2 3 3 4)
RECRUIT_NACK_SEND:                       # AI [162]: link r13. r7 = requester core*16 + ctx in its low 17 bits. Uses r9-r10.
    srl r9, r7, 27                       # AI [244]: bit 27 = busy-tree pick: nobody to NACK
    and r9, r9, 1
    and r10, r10, 0
    bne r9, r10, RNS_GATE, true
    and r9, r7, 0xF
    add r9, r9, 16
    srl r10, r7, 4
    and r10, r10, 0x1FFF
    sll r10, r10, 6
    or r10, r10, r9
    lw r9, RECRUIT_NACK
    sendflit r9, r10
RNS_GATE:
    getclk r9                            # AI [192] (Alex): a core that NACKs may not register as idle for NACK_NO_IDLE cycles:
    lw r10, NACK_NO_IDLE                 #   push the idle-registration gate (CLONE_WARMUP, checked by every registration path)
    add r9, r9, r10                      #   to now + 500K, unless it is already later. Still uses r9-r10 only.
    lw r10, CLONE_WARMUP
    blte r9, r10, RNS_RET, false  # AI [285] (Alex): hint true -> false (taken 0.0% of 2068, Y36 6-18M)
    sw r9, CLONE_WARMUP
RNS_RET:
    jmp r15, r13
SLOT_UPD_INTERRUPT_36:                   # AI [184] (Alex): mailbox 36: my new index in my node's core list. Same convention as
    add r4, r8, 0                        #   RECRUIT_INTERRUPT (return address r8 -> r4; uses r4, r6, r7, r14).
    intdis 36
    and r14, r14, 0
    add r6, r14, 36
    add r7, r14, SU36_GATE               # AI [388] (Alex): mailbox 36 is enabled on every worker: same gate as EAT_RAY_INTERRUPT
    atomadd r7, r7, 1
    bne r7, r14, SU36_NONE, false        # AI [388]: another context is serving 36
    nonblock r7, r6
    bne r7, r14, SU36_HAVE, true
    sw r14, SU36_GATE                    # AI [388]: empty: release
SU36_NONE:                               # AI [388]
    intena 36
    jmp r15, r4
SU36_HAVE:
    block r7, r6
    sw r14, SU36_GATE                    # AI [388]: popped: release
    sw r7, CLONE_MY_SLOT
    intena 36
    jmp r15, r4
RECRUIT_INTERRUPT:                       # AI [162]: pipe 35 (context 15 only): {requester core*16 + ctx}. Accept if I am registered idle
    add r4, r8, 0                        #   and the clone slot is free (context 0 then drains and ACKs or NACKs); else NACK now.
    intdis 35                            #   Same handler convention as EAT_RAY_INTERRUPT (return address r8 -> r4; uses r4, r6-r14).
    and r14, r14, 0
    add r6, r14, 35
    nonblock r7, r6
    bne r7, r14, RI_GO, true
    intena 35
    jmp r15, r4
RI_GO:
    block r7, r6
    lw r9, PREVIOUSLY_IDLE
    beq r9, r14, RI_NACK, true           # not (or no longer) registered idle
    lw r9, REQ_ACTIVE
    bne r9, r14, RI_NACK, true           # I am recruiting myself
    add r9, r14, CLONE_BUSY
    atomadd r9, r9, 1
    bne r9, r14, RI_NACK, true           # the clone slot is taken (an emergency claim)
    add r9, r14, 1
    sll r9, r9, 30
    or r9, r9, r7
    sw r9, CLONE_TGT
    getclk r9
    sw r9, CLONE_TGT_TIME
    sw r14, CLONE_TAKEN
    sw r14, PREVIOUSLY_IDLE              # popped from the tree: no longer registered
    intena 35
    jmp r15, r4
RI_NACK:
    sw r14, PREVIOUSLY_IDLE              # AI [243] fix of [237]: my tree entry was just popped, so drop the registration too (the core registers again later). Without this, a popped core that NACKed (recruiting itself / clone slot busy) stayed flagged idle with no tree entry forever: Y9 had 4,367 flagged, 7 entries
    jmp r13, RECRUIT_NACK_SEND
    intena 35
    jmp r15, r4

triangle_intersect: 
    #void Triangle_Intersect(Triangle *tri, Ray *ray, Vertex *vertices)
    # tri in r2 = index ptr, ray is in r0, i won't touch r3 or r2 or r1. 
    lw r13, INDEX_ARRAY_BASE                   # r13 = Vertex * vertices
    and r14, r14, 0
    add r4, r14, RAY_TRIANGLE_REG_SPILL
    and r5, r15, 0xF
    sll r5, r5, 6
    add r4, r4, r5
    add r8, r2, r13
    lhu r5, r8, 4
    lhu r6, r8, 6
    lhu r7, r8, 8
    lw r8, VERTEX_ARRAY_BASE
    add r5, r5, r8 #v0
    add r6, r6, r8 #V1
    add r7, r7, r8 #V2
    lw r12, r5, 0 #v0x
    lw r9, r6, 0
    fpsub.32 r8, r9, r12 #e1x
    lw r9, r6, 4
    lw r13, r5, 4 #v0y
    fpsub.32 r9, r9, r13 #e1y
    lw r10, r6, 8 
    lw r14, r5, 8 #v0z
    fpsub.32 r10, r10, r14 #e1z
    sw r8, r4, 0
    sw r9, r4, 4
    sw r10, r4, 8
    lw r8, r7, 0
    lw r9, r7, 4
    lw r10, r7, 8
    fpsub.32 r8, r8, r12 #e2x
    fpsub.32 r9, r9, r13 #e2y
    fpsub.32 r10, r10, r14 #e2z i have 11-14 now i think
    sw r8, r4, 12
    sw r9, r4, 16
    sw r10, r4, 20
    lw r11, r0, 16 #dy
    fpmul.32 r11, r11, r10 # ray->dy * e2z
    lw r12, r0, 20 #dz
    fpmul.32 r13, r9, r12 #ray->dz * e2y I now have  r14, r10 available
    fpsub.32 r11, r11, r13 #px, now available registers are r13, r14, r10
    fpmul.32 r12, r12, r8 # ray->dz * e2x 
    lw r14, r0, 12 #dx
    fpmul.32 r13, r14, r10 #ray->dx * e2z
    fpsub.32 r13, r12, r13 #py i now have r12, r10
    fpmul.32 r14, r14, r9  #ray->dx * e2y
    lw r12, r0, 16 #dy
    fpmul.32 r12, r12, r8 #ray->dy * e2x
    fpsub.32 r14, r14, r12 #pz
    and r12, r12, 0
    fpsetacc.32 r12
    lw r8, r4, 0
    lw r9, r4, 4
    lw r10, r4, 8
    fpmac.32 r8, r11
    fpmac.32 r9, r13
    fpmac.32 r10, r14
    fpstoreacc.32 r8
    beq r8, r12, TRIANGLE_INTERSECT_RETURN, false #I have 9, 10, and 12 available
    lw r6, r0, 0
    lw r7, r5, 0
    fpsub.32 r6, r6, r7
    lw r7, r0, 4
    lw r9, r5, 4
    fpsub.32 r7, r7, r9
    lw r9, r0, 8
    lw r10, r5, 8
    fpsub.32 r9, r9, r10
    and r10, r10, 0
    fpsetacc.32 r10
    fpmac.32 r6, r11 
    fpmac.32 r7, r13
    fpmac.32 r9, r14
    fpstoreacc.32 r12
    sw r6, r4, 32
    sw r7, r4, 36
    sw r9, r4, 40
    fplt r6, r10, r8
    beq r6, r10, TRIANGLE_INTERSECT_ELSE_BLOCK_1, true  # AI fix [87]: was bne, so det > 0 got the det < 0 test (reject u > 0) and vice versa:   AI [285] (Alex): hint false -> true (taken 51.9% of 26379788, Y36 6-18M)
                                                          #   every triangle was rejected (run 53: 1301 det checks, 0 past the u/v tests)
    fplt r6, r12, r10
    fplt r7, r8, r12
    or r6, r6, r7
    bne r6, r10, TRIANGLE_INTERSECT_RETURN, false  # AI [285] (Alex): hint true -> false (taken 44.5% of 12678585, Y36 6-18M)
    beq r15, r15, TRIANGLE_INTERSECT_END_IF_BLOCK_1, true
TRIANGLE_INTERSECT_ELSE_BLOCK_1:
    fplt r6, r10, r12
    fplt r7, r12, r8
    or r6, r6, r7
    bne r6, r10, TRIANGLE_INTERSECT_RETURN, false  # AI [285] (Alex): hint true -> false (taken 46.4% of 13701108, Y36 6-18M)
TRIANGLE_INTERSECT_END_IF_BLOCK_1:
    sw r11, r4, 44
    sw r13, r4, 48
    sw r14, r4, 52
    lw r6, r4, 40
    lw r7, r4, 0
    lw r9, r4, 4 #e1y
    fpmul.32 r10, r6, r7 #tz * e1x
    fpmul.32 r6, r6, r9  #tz * e1y
    lw r11, r4, 36 #ty
    fpmul.32 r13, r11, r7 #ty * e1x
    lw r7, r4, 8 #e1z
    fpmul.32 r14, r7, r11 #ty * e1z
    fpsub.32 r14, r14, r6 #qx
    lw r6, r4, 32 #tx
    fpmul.32 r7, r6, r7 #tx * e1z
    fpsub.32 r10, r10, r7 #qy
    fpmul.32 r9, r9, r6 #tx * e1y
    fpsub.32 r9, r9, r13 #qz
    and r11, r11, 0
    fpsetacc.32 r11
    lw r6, r0, 12
    fpmac.32 r6, r14
    lw r6, r0, 16
    fpmac.32 r6, r10
    lw r6, r0, 20
    fpmac.32 r6, r9
    fpstoreacc.32 r7 #r7 = v_unscaled
    fpadd.32 r12, r7, r12 #r12 = uv_sum
    fplt.32 r13, r11, r8 #r8 = det
    beq r13, r11, TRIANGLE_INTERSECT_ELSE_BLOCK_2, true  # AI [285] (Alex): hint false -> true (taken 51.1% of 14383411, Y36 6-18M)
    fplt.32 r5, r7, r11
    fplt.32 r6, r8, r12
    or r5, r5, r6
    beq r5, r11, TRIANGLE_INTERSECT_END_IF_BLOCK_2, true  # AI fix [87]: was bne (continued when the v test FAILED, returned when it passed)
    beq r15, r15, TRIANGLE_INTERSECT_RETURN, true
TRIANGLE_INTERSECT_ELSE_BLOCK_2:
    fplt.32 r5, r11, r7
    fplt.32 r6, r12, r8
    or r5, r5, r6
    beq r5, r11, TRIANGLE_INTERSECT_END_IF_BLOCK_2, true  # AI fix [87]: was bne (continued when the v test FAILED, returned when it passed)
    beq r15, r15, TRIANGLE_INTERSECT_RETURN, true
TRIANGLE_INTERSECT_END_IF_BLOCK_2:
    fpsetacc.32 r11
    lw r5, r4, 12
    fpmac.32 r5, r14
    lw r5, r4, 16
    fpmac.32 r5, r10
    lw r5, r4, 20
    fpmac.32 r5, r9
    fpstoreacc.32 r5 #t_unscaled
    lw r6, EPSILON
    fpmul.32 r6, r6, r8 #tmin_scaled
    lw r7, r0, 36
    fpmul.32 r7, r7, r8 #tmax_scaled
    fplt.32 r9, r11, r8
    beq r9, r11, TRIANGLE_INTERSECT_ELSE_BLOCK_3, true  # AI [285] (Alex): hint false -> true (taken 50.0% of 8335470, Y36 6-18M)
    fplt.32 r6, r5, r6
    fplt.32 r7, r7, r5
    or r6, r6, r7
    beq r11, r6, TRIANGLE_INTERSECT_END_IF_BLOCK_3, false
    beq r15, r15, TRIANGLE_INTERSECT_RETURN, true
TRIANGLE_INTERSECT_ELSE_BLOCK_3:
    fplt.32 r6, r6, r5
    fplt.32 r7, r5, r7
    or r6, r6, r7
    beq r11, r6, TRIANGLE_INTERSECT_END_IF_BLOCK_3, false
    beq r15, r15, TRIANGLE_INTERSECT_RETURN, true
TRIANGLE_INTERSECT_END_IF_BLOCK_3:
    add r9, r8, 0
    jmp r10, RECIPROCAL
    fpmul.32 r5, r5, r9
    sw r5, r0, 36
    lw r6, INDEX_ARRAY_BASE         # AI fix: tri id is at INDEX_ARRAY_BASE + r2 (was `lw r6, r2, 0`, an absolute SRAM read into code)
    add r6, r6, r2
    lw r6, r6, 0
    sw r6, r0, 56
    beq r15, r15, TRIANGLE_INTERSECT_RETURN, true

RECIPROCAL:
    lw r11, NEG_MAX                     # r11 = 0x80000000
    and r12, r11, r9                    # r12 = sign bit
    xor r11, r11, 0xFFFF                # r11 = 0x7FFFFFFF
    and r11, r11, r9                    # r11 = |x|
    srl r13, r11, 23                    # r13 = exp (from |x|, NO sign pollution)
    sub r13, r13, 253                   # r13 = 253 - exp = new_exp
    srl r9, r11, 10                     # r9 = |x| >> 10 (from |x|, NO sign pollution)
    and r9, r9, 0x1FFC                  # 11-bit mantissa index, byte-aligned
    lw r14, DIV_TABLE_HIGH
    setmembits r14, r14
    lw r14, DIV_TABLE_LOW
    add r14, r14, r9
    lw_d r9, r14, 0                     # table lookup
    sll r14, r13, 23                    # r14 = new_exp << 23
    or r9, r14, r9                      # r9 = seed (no sign pollution now)
    fpmul.32 r13, r11, r9               # |x| * seed (should be ≈ 1.0)
    lw r11, TWO
    fpsub.32 r13, r11, r13              # 2 - |x|*seed
    fpmul.32 r9, r9, r13                # NR refined seed
    or r9, r9, r12                      # restore sign
    setmembits r14, r14
    jmp r15, r10

INV_SQRT:                                # AI [205] (Alex): back for the final pass, with the [204] exponent fix (380, not 381). Link r9,
    srl r10, r8, 11                      #   r8 in / out (= 1/sqrt(r8)), clobbers r10-r14, membits restored
    lw r11, INV_SQRT_TABLE_HIGH
    setmembits r11, r11                  # swap membits (r11 = old membits)
    lw r12, INV_SQRT_TABLE_LOW
    srl r13, r8, 23                      # E
    sub r13, r13, 380                    # 380 - E (imm sub = imm - rs)
    srl r13, r13, 1
    sll r13, r13, 23                     # result exponent
    and r10, r10, 0x1FFF
    sll r10, r10, 2
    add r12, r12, r10
    lw_d r12, r12, 0                     # seed mantissa (table: odd E 1/sqrt(1+m), even E sqrt2/sqrt(1+m))
    or r12, r12, r13
    lw r13, HALF
    fpmul.32 r13, r13, r8
    lw r14, ONE_POINT_FIVE
    fpmul.32 r13, r13, r12
    fpmul.32 r13, r13, r12
    fpsub.32 r8, r14, r13                # 1.5 - 0.5*x*est^2
    fpmul.32 r8, r8, r12                 # one Newton step (max rel. error ~1.5e-7 over 1e-6..1e8, checked offline)
    setmembits r11
    jmp r15, r9

AABB_INTERSECT: #do not use r4, r9. r0 = ray, r1 = node, r7 = 0
    lw r2, r1, 0                        
    lw r3, r0, 0
    fpsub.32 r2, r2, r3                   # float t1 = (node->min_x - ray->ox) * ray->inv_dx
    lw r5, r0, 24
    fpmul.32 r2, r2, r5                   # t1 *= ray->inv_dx
    lw r6, r1, 4
    fpsub.32 r3, r6, r3                   # float t2 = (node->max_x - ray->ox) * ray->inv_dx
    fpmul.32 r3, r3, r5                   # t2 *= ray->inv_dx
    fpminmax.32 r12, r2, r3, false         # float tmin = min(t1, t2)
    fpminmax.32 r3, r2, r3, true          # float tmax = max(t1, t2)
    lw r2, r0, 36
    fpminmax.32 r13, r2, r3, false          # tmax = min(tmax, ray->t_max)
    lw r10, EPSILON                     # AI [109]: epsilon stays in r10 for the y/z axes
    fpminmax.32 r12, r12, r10, true     # AI [109]: tmin = max(tmin, epsilon), so one compare covers both
    fplt.32 r11, r13, r12               # AI [228]: r11 = 1 on MISS (tmax < tmin). Flat boxes (tmin == tmax) now hit
    bne r7, r11, AABB_INTERSECT_RETURN, false  # AI [228]: miss -> return r11 = 1
    #doing y now
    lw r2, r1, 8
    lw r3, r0, 4
    fpsub.32 r2, r2, r3                   # float t1 = (node->min_x - ray->ox) * ray->inv_dx
    lw r5, r0, 28
    fpmul.32 r2, r2, r5                   # t1 *= ray->inv_dx
    lw r6, r1, 12
    fpsub.32 r3, r6, r3                   # float t2 = (node->max_x - ray->ox) * ray->inv_dx
    fpmul.32 r3, r3, r5                   # t2 *= ray->inv_dx
    fpminmax.32 r5, r2, r3, false         # float tmin = min(t1, t2)
    fpminmax.32 r3, r2, r3, true          # float tmax = max(t1, t2)
    fpminmax.32 r13, r13, r3, false          # tmax = min(tmax, ray->t_max)
    fpminmax.32 r12, r12, r5, true          # tmin = max(tmin, t1)
    fplt.32 r11, r13, r12               # AI [228]: r11 = 1 on MISS (tmax < tmin). Flat boxes (tmin == tmax) now hit
    bne r7, r11, AABB_INTERSECT_RETURN, false  # AI [228]: miss -> return r11 = 1
    #doing z now
    lw r2, r1, 16                           # r2 = node->z_min
    lw r3, r0, 8                            # r3 = ray->oz
    fpsub.32 r2, r2, r3                     # r2 = node->z_min - ray->oz
    lw r5, r0, 32                           # r5 = ray->inv_dz
    fpmul.32 r2, r2, r5                     # tz1 = (node->z_min - ray->oz) * ray->inv_dz
    lw r6, r1, 20                           # r6 = node->z_max
    fpsub.32 r3, r6, r3                     # r3 = node->z_max - ray->oz
    fpmul.32 r3, r3, r5                     # tz2 = (node->z_max - ray->oz) * ray->inv_dz
    fpminmax.32 r5, r2, r3, false           # r5 = min(tz1, tz2)
    fpminmax.32 r3, r2, r3, true            # r3 = max(tz1, tz2)
    fpminmax.32 r13, r13, r3, false         # tmax = min(tmax, max(tz1, tz2))
    fpminmax.32 r12, r12, r5, true          # tmin = max(tmin, min(tz1, tz2))
    fplt.32 r11, r13, r12               # AI [228]: r11 = 1 on MISS (tmax < tmin). Flat boxes (tmin == tmax) now hit
    beq r15, r15, AABB_INTERSECT_RETURN, true # return r11

#UNCONDITIONAL BRANCH

EAT_RAY_INTERRUPT: #working with r6-r14
    add r4, r8, 0                           # r4 = return address (saved from r8 by caller convention)
    intdis 32                               # disable_interrupts(channel)
    and r14, r14, 0                         # r14 = 0 (zero register)   AI [388]: moved up (the gate below needs it)
    add r7, r14, EAT_GATE_32                # AI [388] (Alex): mailbox gates, as in the branch handler: only the holder checks and pops,
    atomadd r7, r7, 1                       #   and releases right after the pop (or at once if the mailbox is empty). Old value 0 wins.
    bne r7, r14, EAT_TRY_33, false          # AI [388]: another context is serving 32
    nonblock r7, 32                             # r7 = nb_recv(channel) (0 if no message waiting)
#AI[388]and r14, r14, 0                         # r14 = 0 (zero register)
    bne r14, r7, CONTINUE_WITH_EAT_RAY_INTERRUPT, false  # if message waiting goto CONTINUE_WITH_EAT_RAY_INTERRUPT   AI [285] (Alex): hint true -> false (taken 29.7% of 27707473, Y36 6-18M)
    sw r14, EAT_GATE_32                     # AI [388]: 32 empty: release its gate
EAT_TRY_33:                                 # AI [388]
    add r7, r14, EAT_GATE_33                # AI [388]
    atomadd r7, r7, 1
    bne r7, r14, EAT_NONE, false            # AI [388]: another context is serving 33
    nonblock r7, 33                         # AI fix [122b]: also take pipe 33. Interrupt enables survive a clone reboot, so a former
    bne r14, r7, EAT_RAY_FROM_33, false  #   branch core can have 33 enabled; a request left there made that context re-enter   AI [285] (Alex): hint true -> false (taken 0.0% of 19476919, Y36 6-18M)
    sw r14, EAT_GATE_33                     # AI [388]: 33 empty: release its gate
EAT_NONE:                                   # AI [388]
    intena 32                               #   this handler forever. It now gets the normal wrong-core reject below.
    jmp r15, r4                             # return
EAT_RAY_FROM_33:
    block r7, 33
    sw r14, EAT_GATE_33                     # AI [388]: popped: release the gate
    beq r15, r15, EAT_RAY_GOT, true
CONTINUE_WITH_EAT_RAY_INTERRUPT:
    block r7, 32                                # r7 = blocking_recv(channel) (full flit value)
    sw r14, EAT_GATE_32                     # AI [388]: popped: release the gate
EAT_RAY_GOT:
    lw r6, FWD_CNT                          # AI [231] (Alex, Y1): one more forward request this window (idle rule)
    add r6, r6, 1
    sw r6, FWD_CNT
    add r5, r7, 0                           # save full message
    and r6, r15, 0xF                        # save return address to per-thread SRAM slot
    sll r6, r6, 2
    add r6, r6, EAT_RAY_RETURN_ADDR
    sw r4, r6, 0
    lw r8, EAT_RAY_MASK                     # r8 = EAT_RAY_MASK (isolates core_id field)
    and r8, r7, r8                          # r8 = core_id = flit & EAT_RAY_MASK
    srl r13, r7, 17                         # r13 = node_id = flit >> 17
    lw r9, ROOT_NODE_ID              # r9 = self.node_id (sender side)
    beq r13, r9, NODE_IDS_MATCH, true      # if node_id == sender_node_id goto NODE_IDS_MATCH
reject_ray_interrupt:
    and r6, r15, 0xF                        # reset saved return addr (not reaching SEND_ACK_PACKET)
    sll r6, r6, 2
    add r6, r6, EAT_RAY_RETURN_ADDR
    and r9, r9, 0
    add r9, r9, -1
    sw r9, r6, 0
    add r10, r14, 8                         # r10 = wrong_core = 8 (reject code)
    sll r10, r10, 24                        # r10 = wrong_core << 24
    and r11, r5, 0xF                       # r11 = self.thread_id (low 4 bits)
    srl r12, r5, 4                          # AI fix [47]: full 13-bit core id (was `and r12, r5, 0xFFF0`, 12 bits: cores >= 4096 misrouted)
    sll r12, r12, 19
    srl r12, r12, 13                        # r12 = core_id << 6 (channel position)
    add r11, r11, 16                        # r11 = self.thread_id + 16 (send channel)
    or r11, r12, r11                        # r11 = destination flit (channel | thread_id)
    sendflit r10, r11                       # send_flit(wrong_core << 24, dest) (reject: wrong node)
    intena 32                               # enable_interrupts(channel)
    jmp r15, r4                             # return
NODE_IDS_MATCH:
    lw r7, LOCAL_QUEUE_FLUSHING             # r7 = *(self.local_queue_flushing)
    bne r14, r7, reject_ray_interrupt, false # if flushing_queue != 0 goto reject_ray_interrupt
    lbu r9, r0, 63                          # r7 = ray->active_ray (byte at ray+63)
    add r7, r0, 0                           # r9 = local_queue = ray base address
    add r9, r14, RAY_QUEUE_CNT                # r9 = sender ray queue base address
    add r7, r9, 4                           # AI [270] (Alex): try_push (see branch). r9 = RAY_QUEUE_CNT; slots at +4 .. +1028
    add r12, r9, 1028
LQ_PUSH_SCAN:
    lw r10, r7, 44                          # peek the slot state
    bne r10, r14, LQ_PUSH_NEXT, false  # AI [285] (Alex): hint true -> false (taken 46.6% of 15194753, Y36 6-18M)
    add r10, r7, 44
    atomadd r11, r10, 1                     # try to claim
    beq r11, r14, LQ_PUSH_WON, true
    atomadd r11, r10, -1                    # lost the race: undo
LQ_PUSH_NEXT:
    add r7, r7, 64
    bgt r12, r7, LQ_PUSH_SCAN, true
    add r7, r14, 7                          # r7 = reject_ray = 7 (reject code)
    sll r7, r7, 24                          # r7 = reject_ray << 24
    srl r9, r8, 4 # was and r9, r8, 0xF0    # r9 = core_id high nibble
    sll r9, r9, 19                          # r9 = high nibble shifted to channel position
    srl r9, r9, 13
    and r8, r8, 0xF                         # r8 = core_id low nibble (thread_id)
    add r8, r8, 16                          # r8 = thread_id + 16 (send channel)
    or r9, r9, r8                           # r9 = destination flit
    sendflit r7, r9                         # send_flit(reject_ray << 24, dest) (queue full)
    getclk r7                               # AI [231] (Alex, Y1): BUSY: 3 rejects within Y1_REJ_WIN (75K) -> ask for help. REJ_CNT = time
    lw r9, REJ_CNT                          #   of the reject two before this one, REJ_LAST_TS = the previous one (accepted rays in between
    lw r10, REJ_LAST_TS                     #   do not reset it). The request goes out from the next worker in ray_done (NL_WANT_REQ).
    sw r10, REJ_CNT
    sw r7, REJ_LAST_TS
    beq r9, r14, REJ_CNT_KEEP, true         # fewer than 3 rejects so far
    sub r9, r7, r9
    lw r10, Y1_REJ_WIN
    blte r10, r9, REJ_CNT_KEEP, false  # the 3rd-last is older than the window   AI [285] (Alex): hint true -> false (taken 43.2% of 43948, Y36 6-18M)
    sw r14, REJ_CNT                         # start over after asking
    sw r14, REJ_LAST_TS
    add r9, r14, 1
    sw r9, NL_WANT_REQ
REJ_CNT_KEEP:
    intena 32                               # enable_interrupts(channel)
    jmp r15, r4                             # return
LQ_PUSH_WON:                                # AI [270]: r7 = my slot
    atomadd r11, r9, 1                      # count++ (claimed, not yet freed; r9 = RAY_QUEUE_CNT)
RECEIVE_RAY_DATA:
    add r9, r14, 5                          # r9 = ray_ack = 5 (ack code)
    sll r9, r9, 24                          # r9 = ray_ack << 24
    or r9, r9, r15                          # r9 = ray_ack << 24 | self (thread_id in low bits)
    srl r10, r8, 4                          # r10 = core_id high nibble
    sll r10, r10, 19                         # r10 = high nibble shifted to channel position
    srl r10, r10, 13
    and r8, r8, 0xF                         # r8 = core_id low nibble (thread_id)
    add r8, r8, 16                          # r8 = thread_id + 16 (send channel)
    or r10, r10, r8                         # r10 = destination flit
    sendflit r9, r10                        # send_flit(ray_ack << 24 | self, dest) (signal ready to receive)
    and r8, r15, 0xF                        # r8 = self.thread_id (receive channel low bits)
    block r9, r8                            # r9  = ray_data[0]  = blocking_recv(channel)
    block r10, r8                           # r10 = ray_data[1]
    block r11, r8                           # r11 = ray_data[2]
    block r12, r8                           # r12 = ray_data[3]
    sw r9, r7, 0                            # slot[0]  = ray_data[0]
    sw r10, r7, 4                           # slot[4]  = ray_data[1]
    sw r11, r7, 8                           # slot[8]  = ray_data[2]
    sw r12, r7, 12                          # slot[12] = ray_data[3]
    block r9, r8                            # r9  = ray_data[4]
    block r10, r8                           # r10 = ray_data[5]
    block r11, r8                           # r11 = ray_data[6]
    block r12, r8                           # r12 = ray_data[7]
    sw r9, r7, 16                           # slot[16] = ray_data[4]
    sw r10, r7, 20                          # slot[20] = ray_data[5]
    sw r11, r7, 24                          # slot[24] = ray_data[6]
    sw r12, r7, 28                          # slot[28] = ray_data[7]
    block r9, r8                            # r9  = ray_data[8]
    block r10, r8                           # r10 = ray_data[9]
    block r11, r8                           # r11 = ray_data[10]
    block r12, r8                           # r12 = ray_data[11]
    sw r9, r7, 32                           # slot[32] = ray_data[8]
    sw r10, r7, 36                          # slot[36] = ray_data[9]
    sw r11, r7, 40                          # slot[40] = ray_data[10]
#AI[270]    sw r12, r7, 44                          # slot[44] = ray_data[11]   AI [270]: word 11 is the slot state now
    block r9, r8                            # r9  = ray_data[12]
    block r10, r8                           # r10 = ray_data[13]
    block r11, r8                           # r11 = ray_data[14]
    block r12, r8                           # r12 = ray_data[15]
    sw r9, r7, 48                           # slot[48] = ray_data[12]
    sw r10, r7, 52                          # slot[52] = ray_data[13]
    sw r11, r7, 56                          # slot[56] = ray_data[14]
    sw r12, r7, 60                          # slot[60] = ray_data[15]
#AI[270]    add r9, r14, 1                          # AI fix [83]: publish the slot only now. RAY_QUEUE_CNT was bumped before the 16 words arrived
#AI[270]    sb r9, r7, 63                           #   (the `block` receives switch contexts), so ray_done could copy a half-empty slot: zero rays
    add r9, r7, 44                          # AI [270]: publish (state +64) after all 16 words are in
    atomadd r9, r9, 64
                                            #   (run 49: ~1800 leaf contexts stuck traversing all-zero rays). Consumers now wait for byte 63.
    and r9, r14, 0                          # reset EAT_RAY_RETURN_ADDR[tid] = -1
    add r9, r9, -1
    and r10, r15, 0xF
    sll r10, r10, 2
    add r10, r10, EAT_RAY_RETURN_ADDR
    sw r9, r10, 0
                                            # AI fix [52]: removed `lw r1, ROOT_NODE_ADDRESS` here. This handler runs inside whatever context yielded,
                                            #   and traversal yields at START_SEARCHING on every step, so it reset that context's current node (r1)
                                            #   to the leaf root mid-traversal (left over from the direct-deposit path disabled in [16]).
    intena 32                               # enable_interrupts(channel)
    jmp r15, r4                             # return

IRQ_CTX:                                 # AI [115]: dedicated interrupt context (15). Handlers return to the yield.
    intena 32
    intena 33                            # AI [122b]: back on (was off in [116b]): the leaf handler now takes 33 too, so a stray
    intena 34                            #   request there gets a reject instead of waiting forever.
    intena 35                            # AI [162]: recruit requests
    intena 36                            # AI [184]: core-list index updates
    and r3, r3, 0                        # AI [162]: r3 = 0 for this loop (handlers use r4-r14)
IRQ_CTX_LOOP:
#AI[382]    yield r8
#AI[384] switchctx 400                        # AI [382] (Alex): context 15 sleeps 400 cycles per idle pass (was 4 yields back to back: Y70 10-13M, the context-15 loop was ~11% of all instructions). An enabled interrupt (mailbox 32-36) wakes it early ([382] simulator) and the yields below serve it.
    switchctx 2000                       # AI [384] (Alex: only N changes): context-15 idle sleep 2000 (was 400): its work is on a 50K / 30K timer; interrupts wake it
    yield r8                             # AI [222] (Alex): 4 yields per context-15 idle pass (was 1): interrupts are still served at
    yield r8                             #   every yield, but the NL_NEXT / CLONE_TGT check (5 instructions) runs every 4th turn
    yield r8
    getclk r9                            # AI [203] (Alex): cheaper context 15 pass: test NL_NEXT here instead of calling NL_TICK every
    lw r10, NL_NEXT                      #   pass (6 instructions and 2 taken branches per idle pass, was 12 and 4). NL_NEXT = 0 at boot,
    bgt r10, r9, IRQ_NL_SKIP, true       #   so the first pass still calls NL_TICK, which sets the phase-spread first sample time
#AI[203] jmp r2, NL_TICK                      # AI [198] (Alex): node-load controller (sampling, busy / idle decisions)
    jmp r2, NL_TICK                      # AI [198] (Alex): node-load controller; returns r3 = r14 = 0
IRQ_NL_SKIP:
    lw r7, CLONE_TGT                     # AI [162]: a recruit target context 0 has not taken within IDLE_WINDOW gets its NACK here
    beq r7, r3, IRQ_CTX_LOOP, true
    srl r9, r7, 30
#AI[285]beq r9, r3, IRQ_CTX_LOOP, true       #   (bit 28 / 29 targets belong to context 0)
    beq r9, r3, IRQ_CTX_LOOP, false  # AI [285] (Alex): hint true -> false (taken 30.0% of 70269, Y36 6-18M)
    getclk r9
    lw r10, CLONE_TGT_TIME
    sub r9, r9, r10
    lw r10, NACK_TIMEOUT                 # AI [193] (Alex): untaken recruit target NACKed after 30K (was IDLE_WINDOW, 50K)
    bgt r10, r9, IRQ_CTX_LOOP, true
    add r9, r3, CLONE_TAKEN
    atomadd r9, r9, 1
#AI[285]bne r9, r3, IRQ_CTX_LOOP, true       # context 0 took it
    bne r9, r3, IRQ_CTX_LOOP, false  # AI [285] (Alex): hint true -> false (taken 0.0% of 46, Y36 6-18M)
    jmp r13, RECRUIT_NACK_SEND
    sw r3, CLONE_TGT
    sw r3, CLONE_TAKEN
    sw r3, CLONE_BUSY
    beq r15, r15, IRQ_CTX_LOOP, true
NOC_GEO_RECEIVE:                         # AI [102]: link r13, r14 = 0. NoC clone boot: receive the geometry from a live owner of my node
                                         #   (Alex's original protocol: the requester streams its SRAM contents over the NoC) instead of the
                                         #   DFS download from DRAM. Returns (-> DFS from DRAM) if this is no NoC clone, the source no longer
                                         #   owns my node, or nothing arrives within NOC_RX_TIMEOUT cycles.
    lw r12, EMERGENCY_QUEUE_HIGH         # stack 0
    setmembits r12
    srl r11, r15, 4                      # my core id
    sll r12, r11, 2
    lw r10, CLONE_SRC_LOW
    add r12, r12, r10                    # &CLONE_SRC[me]
    lw_d r10, r12, 0                     # source core + 1 (written by my donor path), 0 = none
    beq r10, r14, NOC_RX_FAIL, true
    sw_d r14, r12, 0                     # consume
    add r10, r10, -1
    sll r7, r10, 6                       # source core << 6
    add r6, r14, 16                      # AI [113]: replies (OFFER/REFUSE/BUSY/NACK) come to my response mailbox 16 + context (context 0
NOC_RX_DRAIN:                            #   at boot), lane 0. Only the REQUEST travels on the source's pipe 34 (lane 1). Drop stale words first.
    nonblock r12, r6
    beq r12, r14, NOC_RX_DRAINED, true
    block r12, r6
    beq r15, r15, NOC_RX_DRAIN, true
NOC_RX_DRAINED:
    or r10, r7, 34                       # source, pipe 34
    jmp r12, NOC_NODE_KEY                # r9 = key of my node
    sll r11, r11, 17
    or r5, r11, r9                       # r5 = REQUEST: (my core id << 17) | node key, bit 31 = 0 (r4, r5 are free before the DFS)
    getclk r4
    lw r12, NOC_RX_TIMEOUT
    add r4, r4, r12                      # r4 = deadline
NOC_RX_SEND:
    sendflit r5, r10                     # 1. REQUEST
NOC_RX_WAIT:                             # AI [182] (Alex): no timeout while my REQUEST is outstanding. It always gets exactly one reply:
NOC_RX_GOT:                              #   OFFER / REFUSE / BUSY from the source's pipe-34 handler, or the router's NACK when pipe 34 is
                                         #   full. ([113] gave up after NOC_RX_TIMEOUT, so a late OFFER could arrive after I had left.)
    block r12, r6
    srl r8, r12, 4                       # AI [113]: r8 = the source's streaming context (bits 4..7 of an OFFER, 0 in the others)
    and r8, r8, 0xF
    sll r11, r8, 4
    sub r12, r12, r11                    # strip it
    lw r11, NOC_MAGIC
    beq r12, r11, NOC_RX_GO, true        # 2. OFFER  (0xE0000001 | ctx << 4)
    add r11, r11, 1
#AI[285]beq r12, r11, NOC_RX_FAIL, true      # 2'. REFUSE (0xE0000002): the source left the node
    beq r12, r11, NOC_RX_FAIL, false  # AI [285] (Alex): hint true -> false (taken 0.2% of 958, Y36 6-18M)
    add r11, r11, 1
    beq r12, r11, NOC_RX_BUSY, true      # 2''. BUSY (0xE0000003): it is streaming to another clone
    add r11, r11, 1
    beq r12, r11, NOC_RX_BUSY, true      # AI [113] 2'''. NACK (0xE0000004): the router bounced my REQUEST (source pipe 34 full)
    beq r15, r15, NOC_RX_WAIT, true      # anything else: stale, ignore
NOC_RX_BUSY:
    getclk r12
    add r12, r12, 2000
NOC_RX_PAUSE:
    getclk r11
    bgt r12, r11, NOC_RX_PAUSE, true
    bgt r4, r11, NOC_RX_SEND, true       # ask again until the deadline
    beq r15, r15, NOC_RX_FAIL, true      # (no offer outstanding, so no CANCEL)
NOC_RX_GO:
    srl r11, r15, 4                      # 3. GO = 0xC0000000 | my id: only now does the source stream (on my pipe 0)
    add r12, r14, 3
    sll r12, r12, 30
    or r11, r11, r12
    add r12, r8, 16                      # AI [113]: GO goes to the source's response mailbox 16 + its streaming context, lane 0
    or r12, r7, r12
    sendflit r11, r12
                                         # AI [182] (Alex): no timeout after GO. The source waits for my GO with no timeout and streams as
                                         #   soon as it reads it, so the stream always comes. [113] waited 2 x NOC_GO_TIMEOUT for the first
                                         #   word and then fell back to DRAM: in a slow mesh the stream was still on its way, landed in a
                                         #   mailbox 0 nobody read, filled it and stalled the router (C8 / C10: ~200 MAILBOX FULL, all
                                         #   mailbox 0, all from a core owning the same node; C10's cliff).
NOC_RX_REGION:                           # stream: {SRAM addr, word count, words...}*, 0
    block r9, r14
#AI[285]beq r9, r14, NOC_RX_OK, true
    beq r9, r14, NOC_RX_OK, false  # AI [285] (Alex): hint true -> false (taken 11.1% of 15948, Y36 6-18M)
    block r10, r14
NOC_RX_WORD:
    block r11, r14
    sw r11, r9, 0
    add r9, r9, 4
    add r10, r10, -1
    bne r10, r14, NOC_RX_WORD, true
    beq r15, r15, NOC_RX_REGION, true
NOC_RX_OK:
    add r9, r14, 1
    sw r9, NOC_CLONED                    # leaf dfs_done skips the DRAM index/vertex copy
    lw r12, RAY_QUEUE_HIGH
    setmembits r12
    beq r15, r15, dfs_done, true
NOC_RX_FAIL:
    jmp r15, r13
NOC_GEO_SEND_INTERRUPT:                  # AI [102]: pipe 34 (was the unfinished SWITCH_ROLES_INTERRUPT). A NoC clone asks for my geometry:
                                         #   flit 1 = its core id, flit 2 = the queue address of the node it is joining. Same handler
    add r4, r8, 0                        #   convention as EAT_RAY_INTERRUPT (return address r8 -> r4; uses r4, r6-r14).
    intdis 34
    and r14, r14, 0
    add r6, r14, 34
    nonblock r7, r6
    bne r7, r14, NOC_GS_GO, true
    intena 34
    jmp r15, r4
NOC_GS_GO:
    block r7, r6                         # one handshake word
    srl r9, r7, 31
    beq r9, r14, NOC_GS_REQ, true
    intena 34                            # AI [113]: only REQUESTs travel on pipe 34 now; a bit-31 word is stale: drop
    jmp r15, r4
NOC_GS_REQ:
    add r9, r14, NOC_GS_BUSY             # AI [102b]: one stream at a time per core
    atomadd r9, r9, 1
    bne r9, r14, NOC_GS_BUSYREPLY, false
    sll r11, r7, 15
    srl r11, r11, 15                     # its key
    srl r7, r7, 17                       # clone core id
    jmp r12, NOC_NODE_KEY                # r9 = my node's key
    sll r13, r7, 6
    or r13, r13, 16                      # AI [113]: clone's response mailbox 16 (it asks from context 0 at boot), lane 0
    lw r10, NOC_MAGIC
    beq r9, r11, NOC_GS_OFFER, true
    add r10, r10, 1                      # 2'. REFUSE: I no longer own that node (it falls back to DRAM)
    sendflit r10, r13
    beq r15, r15, NOC_GS_RET, true
NOC_GS_OFFER:
    and r9, r15, 0xF                     # AI [113]: OFFER = NOC_MAGIC | (my context << 4): the clone sends GO to my 16 + context
    sll r9, r9, 4
    or r9, r10, r9
    sendflit r9, r13                     # 2. OFFER
                                         # AI [182] (Alex): no deadline for the GO. The clone waits for this OFFER with no timeout and
                                         #   answers it with GO at once ([113] dropped the OFFER after NOC_GO_TIMEOUT).
NOC_GS_WAITGO:                           # AI [113]: GO/CANCEL arrive in my own response mailbox 16 + context; I also keep pipe 34 drained
    and r12, r15, 0xF                    #   (contexts switch only on yield/stall, so nobody else reads it while I spin) [102e]
    add r12, r12, 16
    nonblock r9, r12
#AI[285]bne r9, r14, NOC_GS_GOTGO, true
    bne r9, r14, NOC_GS_GOTGO, false  # AI [285] (Alex): hint true -> false (taken 6.2% of 28738, Y36 6-18M)
    nonblock r9, r6
#AI[285]bne r9, r14, NOC_GS_GOTWORD, true
    bne r9, r14, NOC_GS_GOTWORD, false  # AI [285] (Alex): hint true -> false (taken 0.0% of 26966, Y36 6-18M)
    beq r15, r15, NOC_GS_WAITGO, true    # AI [182]: keep waiting (BUSY to other requesters meanwhile)
NOC_GS_GOTWORD:
    block r9, r6
    srl r12, r9, 31
#AI[285]bne r12, r14, NOC_GS_WAITGO, true    # AI [113]: stale bit-31 word on 34: drop
    bne r12, r14, NOC_GS_WAITGO, false  # AI [285] (Alex): hint true -> false (taken 0.0% of 1, Y36 6-18M)
    srl r12, r9, 17                      # another clone's REQUEST: answer BUSY right away
    sll r12, r12, 6
    or r12, r12, 16                      # AI [113]: to its response mailbox 16
    add r8, r10, 2
    sendflit r8, r12
    beq r15, r15, NOC_GS_WAITGO, true
NOC_GS_GOTGO:
    and r12, r15, 0xF                    # AI [113]: read it from my 16 + context
    add r12, r12, 16
    block r9, r12
    sll r12, r9, 3
    srl r12, r12, 3                      # id field
#AI[285]bne r12, r7, NOC_GS_WAITGO, true     # not my clone (stale): keep waiting
    bne r12, r7, NOC_GS_WAITGO, false  # AI [285] (Alex): hint true -> false (taken 0.0% of 1772, Y36 6-18M)
    srl r12, r9, 29
    add r8, r14, 4
#AI[285]beq r12, r8, NOC_GS_RET, true        # 3'. CANCEL (0x80000000 | id)
    beq r12, r8, NOC_GS_RET, false  # AI [285] (Alex): hint true -> false (taken 0.0% of 1772, Y36 6-18M)
    add r8, r14, 6
#AI[285]bne r12, r8, NOC_GS_WAITGO, true     # not a GO either: keep waiting
    bne r12, r8, NOC_GS_WAITGO, false  # AI [285] (Alex): hint true -> false (taken 0.0% of 1772, Y36 6-18M)
    sll r9, r7, 6                        # 3. GO (0xC0000000 | id): stream on the clone's pipe 0
NOC_GS_OK:
    add r10, r14, ROOT_NODE_ADDRESS
    add r11, r14, 1
    jmp r12, NOC_SEND_REGION
    add r10, r14, ROOT_NODE_ID
    add r11, r14, 1
    jmp r12, NOC_SEND_REGION
    add r10, r14, FOUND_LEAF_CORE_INDEX_FOR_BRANCH
    add r11, r14, 1
    jmp r12, NOC_SEND_REGION
    add r10, r14, SRAM_NODE_ALLOC_PTR
    add r11, r14, 1
    jmp r12, NOC_SEND_REGION
    add r10, r14, INDEX_ARRAY_BASE
    add r11, r14, 1
    jmp r12, NOC_SEND_REGION
    add r10, r14, VERTEX_ARRAY_BASE
    add r11, r14, 1
    jmp r12, NOC_SEND_REGION
    add r10, r14, LEAF_GEO_END           # AI fix [118]: send LEAF_GEO_END too. It is set only by the DRAM copy, so a NoC clone kept the
    add r11, r14, 1                      #   image default 0, and when it later served as a source it streamed (0 - NODE_ARRAY_TOP) >> 2
    jmp r12, NOC_SEND_REGION             #   = ~1G words: run 86 had 184 clones and their sources stuck in that stream forever.
    lw r10, NODE_ARRAY_TOP               # nodes + triangle indices + vertices: [NODE_ARRAY_TOP, LEAF_GEO_END)
    lw r11, LEAF_GEO_END
    sub r11, r11, r10
    srl r11, r11, 2
    jmp r12, NOC_SEND_REGION
    sendflit r14, r9                     # end of stream
NOC_GS_RET:
    sw r14, NOC_GS_BUSY
    intena 34
NOC_GS_BACKOFF:
    jmp r15, r4
NOC_GS_BUSYREPLY:                        # AI [102d]: another context is streaming. Read the request and answer BUSY: pipes >= 16 hold one
    srl r7, r7, 17                       #   flit, and an unread word blocks lane 1 (ray requests 32/33) at this router.
    sll r13, r7, 6
    or r13, r13, 16                      # AI [113]: BUSY to the clone's response mailbox 16
    lw r10, NOC_MAGIC
    add r10, r10, 2
    sendflit r10, r13
    intena 34
    jmp r15, r4
NOC_NODE_KEY:                            # AI [102b]: link r12. r9 = ((RAY_QUEUE_HIGH & 3) << 15) | ((RAY_QUEUE_LOW >> 17) & 0x7FFF): identifies my
    lw r9, RAY_QUEUE_HIGH                #   node's queue (queues are 128KB apart from 1_115_000_000 in each stack). Uses r8, r9.
    and r9, r9, 3
    sll r9, r9, 15
    lw r8, RAY_QUEUE_LOW
    srl r8, r8, 17
    and r8, r8, 0x7FFF
    or r9, r9, r8
    jmp r15, r12
NOC_SEND_REGION:                         # link r12: r10 = SRAM address, r11 = word count (skipped if 0), r9 = destination. Uses r13.
    beq r11, r14, NOC_SR_RET, false
    sendflit r10, r9
    sendflit r11, r9
NOC_SR_LOOP:                             # AI [102e]: keep pipe 34 drained while streaming (BUSY to new requests, drop stale words)
    nonblock r8, r6
    bne r8, r14, NOC_SR_POLL, false
NOC_SR_WORD:
    lw r13, r10, 0
    sendflit r13, r9
    add r10, r10, 4
    add r11, r11, -1
    bne r11, r14, NOC_SR_LOOP, true
    beq r15, r15, NOC_SR_RET, true
NOC_SR_POLL:
    block r8, r6
    srl r7, r8, 31
#AI[285]bne r7, r14, NOC_SR_WORD, true       # stale GO/CANCEL: drop
    bne r7, r14, NOC_SR_WORD, false  # AI [285] (Alex): hint true -> false (taken 0.0% of 955, Y36 6-18M)
    srl r7, r8, 17
    sll r7, r7, 6
    or r7, r7, 16                        # AI [113]: BUSY to the clone's response mailbox 16
    lw r8, NOC_MAGIC
    add r8, r8, 2
    sendflit r8, r7                      # BUSY
    beq r15, r15, NOC_SR_WORD, true
NOC_SR_RET:
    jmp r15, r12
download_bvh_tree:
    and r14, r14, 0
    # AI [152] (Alex): point the read-only math tables at this core's own stack (main.rs writes a copy into every stack at
    #   2_000_000_000+). Stack = (core_id >> 12) * 4 + ((core_id >> 5) & 3); membits = stack >> 1, address bit 31 = stack & 1.
    srl r9, r15, 4                       # core id
    srl r10, r9, 12                      # y_stack
    sll r10, r10, 2
    srl r9, r9, 5
    and r9, r9, 3                        # x_stack
    or r9, r9, r10                       # my stack 0..7
    srl r10, r9, 1                       # r10 = membits of my stack
    and r9, r9, 1
    sll r9, r9, 31                       # r9 = bit 31 of my stack
    sw r10, DIV_TABLE_HIGH
    lw r11, DIV_TABLE_LOW
    or r11, r11, r9
    sw r11, DIV_TABLE_LOW
    sw r10, INV_SQRT_TABLE_HIGH
    lw r11, INV_SQRT_TABLE_LOW
    or r11, r11, r9
    sw r11, INV_SQRT_TABLE_LOW
    jmp r13, NOC_GEO_RECEIVE             # AI [102]: returns only when the geometry must come from DRAM (DFS below)

    and r14, r14, 0                          # r14 = 0

    # *(self.sram_alloc_count) = self.node_array_top;
    lw r11, NODE_ARRAY_TOP
    sw r11, SRAM_NODE_ALLOC_PTR

    # set_address_bits(self.node_array_high);
    lw r12, NODE_ARRAY_HIGH
    setmembits r12                      # r11 = old membits (ignored), membits = node_array_high
    lw r12, NODE_ARRAY_LOW

    # stack_top = DFS_STACK;
    add r2, r14, DFS_STACK                   # r2 = stack_top

    # -- push root onto stack --
    lw r9, NODE_INDEX_OF_ROOT
    and r11, r11, 0
FIND_BRANCH_NODE:
    mul r9, r9, 48
    add r9, r9, r12
    lw_d r10, r9, 32
    bne r14, r10, FOUND_BRANCH_CORE_NODE, false
    lw_d r9, r9, 28                        # parent index
    add r11, r9, 0
    beq r15, r15, FIND_BRANCH_NODE, true
FOUND_BRANCH_CORE_NODE:
    lw_d r10, r9, 36
    sw r11, r2, 0                            # dram_idx = 0
    or r11, r14, 0xFFFF
    sh r11, r2, 4                            # parent_ptr = 0xFFFF (null sentinel)
    sh r14, r2, 6                            # patch_left = 0
    sh r14, r2, 8                            # patch_right = 0
    sh r14, r2, 10                           # is_right = 0
    lw r11, RAY_QUEUE_HIGH
    setmembits r11
    lw r11, RAY_QUEUE_LOW
    lw_d r11, r11, 32612
    and r11, r11, 0xFF
    sw r11, r2, 12                          
    lw r11, NODE_ARRAY_HIGH
    setmembits r11
    add r2, r2, 16                           # stack_top++

dfs_loop:
    # if (stack_top == DFS_STACK) goto dfs_done;
    and r14, r14, 0                          #r14 = 0
    add r11, r14, DFS_STACK                  #r11 = DFS_STACK address
#AI[285]beq r2, r11, dfs_done, true              #If stack_top == self.dfs_stack address, go to dfs_done
    beq r2, r11, dfs_done, false  # AI [285] (Alex): hint true -> false (taken 0.3% of 734171, Y36 6-18M)

    add r2, r2, -16                         #stack_top -= 16;
    lw r4, r2, 0                             # dram_idx
    lhu r5, r2, 4                            # parent_ptr
    lhu r6, r2, 6                            # patch_left
    lhu r7, r2, 8                            # patch_right
    lhu r8, r2, 10                           # is_right
    lw r9, r2, 12                            # depth

    add r10, r14, SRAM_NODE_ALLOC_PTR              # address of alloc pointer / next free slot
    atomadd r13, r10, 48                     # r13 = node = atomic_add(sram_slot_address, 48)

    lw r12, NODE_ARRAY_LOW                   # r12 = bottom_node_bits base
    sll r11, r4, 4                           # r11 = dram_idx * 16
    sll r10, r4, 5                           # r10 = dram_idx * 32
    add r12, r12, r11
    add r12, r12, r10                        # r12 = bottom_node_bits + dram_idx * 48

    # -- copy bounding box --
    lw_d r10, r12, 0
    sw r10, r13, 0
    lw_d r10, r12, 4
    sw r10, r13, 4
    lw_d r10, r12, 8
    sw r10, r13, 8
    lw_d r10, r12, 12
    sw r10, r13, 12
    lw_d r10, r12, 16
    sw r10, r13, 16
    lw_d r10, r12, 20
    sw r10, r13, 20
    lbu_d r10, r12, 24
    sb r10, r13, 31
    # -- copy metadata --
    or r10, r14, 0xFFFF
    sh r10, r13, 34                          # core_owner
    lhu_d r10, r12, 42
    beq r14, r10, NOT_BRANCH_IMPORT, true
    lhu_d r10, r12, 40
    sh r10, r13, 40                          # queue_high_bit_addr
    lw_d r10, r12, 36
    add r10, r10, 32612
    sw r10, r13, 36                          # queue_low_bit_addr
    lw_d r10, r12, 44
    add r10, r10, 8192
    sw r10, r13, 44                          # node_id
    beq r15, r15, SKIP_NON_BRANCH_IMPORT, true
NOT_BRANCH_IMPORT:
    lhu_d r10, r12, 40
    sh r10, r13, 40                          # queue_high_bit_addr
    lw_d r10, r12, 36
    sw r10, r13, 36                          # queue_low_bit_addr
    lhu_d r10, r12, 32                       # tri_start (uint16) from DRAM
    sh r10, r13, 32                          # store at SRAM offset 32
    lw_d r10, r12, 44
    sw r10, r13, 44                          # node_id
SKIP_NON_BRANCH_IMPORT:
    add r11, r14, 0xFFFF
    sh r11, r13, 42                          # prev_index = 0xFFFF
    sb r8, r13, 30                           # is_right = is_right (byte field)

    # -- set parent pointer --
    sh r5, r13, 28                           # node->parent = parent_ptr

    # -- default children to null --
    sh r11, r13, 24                          # left_child = 0xFFFF
    sh r11, r13, 26                          # right_child = 0xFFFF

    # core_id = self.thread_id >> 4
    lw r11, RAY_QUEUE_LOW

    and r14, r14, 0
    # if (parent_ptr != 0xFFFF) patch parent child pointer
    or r14, r14, 0xFFFF
    srl r14, r14, 16                         # AI fix [99]: the immediate sign-extends to 0xFFFFFFFF, never equal to the lhu parent_ptr 0xFFFF,
                                             #   so the root was "patched" through patch_left = 0: SRAM word 0 (reboot entry) = 16704. The next
                                             #   reboot of that core hit an invalid opcode (run 67 crash; run 68 BOOT_CLOBBER at this sh).
#AI[285]beq r5, r14, SKIP_PATCH, true
    beq r5, r14, SKIP_PATCH, false  # AI [285] (Alex): hint true -> false (taken 0.3% of 732069, Y36 6-18M)
    and r14, r14, 0
#AI[285]bne r8, r14, PATCH_RIGHT_CHILD, true
    bne r8, r14, PATCH_RIGHT_CHILD, false  # AI [285] (Alex): hint true -> false (taken 50.0% of 729966, Y36 6-18M)
    sh r13, r6, 0                            # *patch_left = node
    beq r15, r15, SKIP_PATCH, true
PATCH_RIGHT_CHILD:
    sh r13, r7, 0                            # *patch_right = node
SKIP_PATCH:
    lbu r10, r13, 30        #load is_right
    and r14, r14, 0         #r14 = 0
#AI[232] bne r14, r14, dfs_loop, false       # AI fix: never taken. Was `bne r10, r14` (is_right != 0 -> dfs_loop): right children were never   AI [232] (Alex): never taken / no-op, removed
                                        #   recursed, so the leaf missed half of the branch treelet and, when its own root is a right child,
                                        #   never set ROOT_NODE_ADDRESS (rays then started at SRAM 0). Full treelet + own subtree fits (worst 32700/32768 B).
    and r3, r3, 0                  # AI [288] (Alex): r3 = 1 if this node's queue is mine: low 32 bits AND high bits (+40) equal (as
    lw r10, r13, 36                #   branch [288]: queue addresses are 33 bits, stacks 1/3, 5/7, 0/2, 4/6 share the low 32).
    bne r10, r11, LEAF_DFS_MINE_DONE, true   #   r1 and r3 are free in this loop.
    lhu r10, r13, 40
    lw r1, RAY_QUEUE_HIGH
    bne r10, r1, LEAF_DFS_MINE_DONE, false
    add r3, r3, 1
LEAF_DFS_MINE_DONE:
    lw r10, r13, 36                #r10 == queue_low_bit_addr   
#AI[288]    bne r10, r11, CHECK_RECURSE, true
    beq r3, r14, CHECK_RECURSE, true   # AI [288]: not mine (33-bit match); r14 = 0 here
    sw r13, ROOT_NODE_ADDRESS          # store the SRAM node pointer
    #lw r10, r13, 44                    # node_id was just copied to SRAM at offset 44
    #sw r10, ROOT_NODE_ID 
    #sw r13, ROOT_NODE_ID
CHECK_RECURSE:
    lw r14, BRANCH_START_OF_GEO
#AI[285]beq r13, r14, DO_RECURSE, true
    beq r13, r14, DO_RECURSE, false  # AI [285] (Alex): hint true -> false (taken 0.3% of 732070, Y36 6-18M)
    # recurse if owner == 0xFFFF || owner == self->core_id
    lbu r10, r13, 31
    and r14, r14, 0
    bne r10, r14, dfs_loop, false
    or r14, r14, 0xFFFF
    lw r10, r13, 36
    beq r10, r14, DO_RECURSE, true
    and r14, r14, 0
#AI[285]beq r10, r11, SET_NODE_ID, true
#AI[288]    beq r10, r11, SET_NODE_ID, false  # AI [285] (Alex): hint true -> false (taken 2.0% of 106336, Y36 6-18M)
    bne r3, r14, SET_NODE_ID, false   # AI [288]: mine (33-bit match); r14 = 0 here
    lw r10, FOUND_LEAF_CORE_INDEX_FOR_BRANCH
    and r14, r14, 0
    bne r14, r10, dfs_loop, false
    beq r15, r15, dfs_loop, true  

#UNCONDITIONAL JUMP

SET_NODE_ID:
    add r10, r14, 1
    sw r10, FOUND_LEAF_CORE_INDEX_FOR_BRANCH
    lw_d r10, r12, 44                        # node_id
    sw r10, ROOT_NODE_ID
    lw r10, SRAM_NODE_ALLOC_PTR
    add r10, r10, -48
    sw r10, ROOT_NODE_ADDRESS

DO_RECURSE:
    # -- push right child first (so left is processed first) --
    and r14, r14, 0
    lw_d r11, r12, 24                        # left index
    srl r11, r11, 8
    add r10, r11, 1                          #right index
    add r12, r9, 1                           # child_depth = depth + 1

    sw r10, r2, 0                            # right_idx
    sh r13, r2, 4                            # parent = node
    add r10, r13, 24
    sh r10, r2, 6                            # patch_left = &node->left_child
    add r10, r13, 26
    sh r10, r2, 8                            # patch_right = &node->right_child
    add r10, r14, 1
    sh r10, r2, 10                           # is_right = 1
    sw r12, r2, 12                           # depth + 1
    add r2, r2, 16

    # -- push left child --
    sw r11, r2, 0                            # left_idx
    sh r13, r2, 4
    add r10, r13, 24
    sh r10, r2, 6
    add r10, r13, 26
    sh r10, r2, 8
    sh r14, r2, 10                           # is_right = 0
    sw r12, r2, 12
    add r2, r2, 16

    beq r15, r15, dfs_loop, true

#UNCONDITIONAL BRANCH

dfs_done:
    # *(self.leaf_core_lookup_table + 256) = self->root_node;
    and r14, r14, 0
    lw r10, JUMP_TO_RAY_EAT_INTERRUPT
#AI[295]sw r10, 65408
    sw r10, 57216                        # AI [295]: 56 KB SRAM: top-of-SRAM slot moved down 8192 (was 65408)
#AI[295]sw r10, 65412
    sw r10, 57220                        # AI [295]: 56 KB SRAM: top-of-SRAM slot moved down 8192 (was 65412)
    lw r10, JUMP_TO_SWITCH_ROLES_INTERRUPT
#AI[295]sw r10, 65416
    sw r10, 57224                        # AI [295]: 56 KB SRAM: top-of-SRAM slot moved down 8192 (was 65416)
    lw r10, JUMP_TO_RECRUIT_INTERRUPT    # AI [162]: pipe 35
#AI[295]sw r10, 65420
    sw r10, 57228                        # AI [295]: 56 KB SRAM: top-of-SRAM slot moved down 8192 (was 65420)
    lw r10, JUMP_TO_SLOT_UPD_36          # AI [184]: mailbox 36
#AI[295]sw r10, 65424
    sw r10, 57232                        # AI [295]: 56 KB SRAM: top-of-SRAM slot moved down 8192 (was 65424)
    lw r10, NOC_CLONED                   # AI [102]: geometry already arrived over the NoC: skip the DRAM index/vertex copy
    bne r10, r14, vertex_copy_done, false
    # set_address_bits(self.node_array_high);
    lw r12, RAY_QUEUE_HIGH
    setmembits r13, r12

    # dram_src = self.leaf_alloc.index_array_low + self.leaf_alloc.index_byte_offset;
    and r1, r1, 0
    add r1, r1, 32612
    lw r2, RAY_QUEUE_LOW
    add r1, r1, r2
    lw_d r2, r1, 0
    srl r2, r2, 8
    lw_d r3, r1, 4
    add r1, r1, 8
    lw r6, SRAM_NODE_ALLOC_PTR# r6 = sram_dst (start of tile data in SRAM)
    add r4, r2, r6              # i = 0
    sw r6, INDEX_ARRAY_BASE     
    sw r4, VERTEX_ARRAY_BASE    
index_copy_loop:
    blte r4, r6, index_copy_done, false

    lw_d r5, r1, 0
    sw r5, r6, 0                # *(sram_dst) = ...
    
    add r1, r1, 4               # dram_src += 4
    add r6, r6, 4               # sram_dst += 4

    beq r15, r15, index_copy_loop, true

index_copy_done:
    add r6, r4, 0
    add r4, r4, r3
    sw r4, LEAF_GEO_END                  # AI [102]: end of this core's geometry (what a NoC clone source streams)
vertex_copy_loop:
    blte r4, r6, vertex_copy_done, false

    lw_d r5, r1, 0
    sw r5, r6, 0                # *(sram_dst) = ...
    
    add r1, r1, 4               # dram_src += 4
    add r6, r6, 4               # sram_dst += 4

    beq r15, r15, vertex_copy_loop, true

vertex_copy_done:

    # uint32_t is_odd_thread = self.thread_id & 1;

    # queue_ptr_address = self.local_ray_queue_head;
    add r1, r14, RAY_QUEUE_HEAD

    sw r14, r1, 0
    sw r14, r1, 4
    sw r14, r1, 8

    add r2, r14, 32
    add r1, r1, 12
queue_loop_1:
#AI[285]beq r2, r14, queue_loop_1_done, true
    beq r2, r14, queue_loop_1_done, false  # AI [285] (Alex): hint true -> false (taken 3.0% of 126524, Y36 6-18M)
    sw r14, r1, 44   # AI [270]: slot state = 0 (free); was sb r14, r1, 63
    add r1, r1, 64
    add r2, r2, -1
    beq r15, r15, queue_loop_1, true

queue_loop_1_done:
    add r1, r14, RAY_QUEUE_HEAD          # AI fix [148]: zero the [124] `used` counter (RAY_QUEUE_HEAD + 2072) too. Only head/tail/count
    add r1, r1, 2072                     #   were cleared, and this SRAM is not downloaded, so a clone kept its old role's data there.
    sw r14, r1, 0
    sw r14, DONE_POLL_CNT                # AI fix [170] (Alex): same as branch: not-downloaded per-core words that nothing wrote before
    sw r14, EAT_GATE_32                  # AI [388]: mailbox gates (not downloaded)
    sw r14, EAT_GATE_33
    sw r14, SU36_GATE
    sw r14, CLONE_NEXT_REQ               #   their first read keep a previous role's data after a clone reboot (cooldowns that never
    sw r14, REJ_LAST_TS                  #   expire, garbage counters). CLONE_WARMUP_DONE is meant to survive reboots and is left alone.
    sw r14, REJ_CNT
#AI[232] sw r14, PULLED_FROM_FULL_QUEUE_CNT   AI [232]: the counter is gone ([231] uses PULL_T1/PULL_T2)

    # *(self.local_queue_flushing) = 0;
    sw r14, LOCAL_QUEUE_FLUSHING

    # *(self.core_handled->previously_idle) = 0;
    sw r14, PREVIOUSLY_IDLE

    # *(local_queue_flushing) = 0;
    sw r14, LOCAL_QUEUE_FLUSHING
#AI[295]lw r10, 65520                        # AI [61]: clone reboot? (flag from initialize_core) -> register as an owner now
    lw r10, 57328                        # AI [295]: 56 KB SRAM: top-of-SRAM slot moved down 8192 (was 65520)
    and r14, r14, 0
    bne r10, r14, HOME_REC_DONE, false   # AI [293] (Alex): first boot: SRAM 65528 (unused interrupt-vector slot of pipe 62) = my home
    lw r10, ROOT_NODE_ID                 #   queue q (a leaf node: bit 15 clear). Survives every later reboot (read by the [293]
#AI[295]sw r10, 65528                        #   end-of-frame reboot).
    sw r10, 57336                        # AI [295]: 56 KB SRAM: top-of-SRAM slot moved down 8192 (was 65528)
    and r10, r10, 0                      # r10 = 0 again: first boot
HOME_REC_DONE:
#AI[285]beq r10, r14, CLONE_REG_DONE, true
    beq r10, r14, CLONE_REG_DONE, false  # AI [285] (Alex): hint true -> false (taken 0.0% of 3834, Y36 6-18M)
#AI[295]sw r14, 65520
    sw r14, 57328                        # AI [295]: 56 KB SRAM: top-of-SRAM slot moved down 8192 (was 65520)
    getclk r10                           # AI [100]: minimum residency: a clone may not register as idle for CLONE_RESIDENCY cycles
    lw r11, CLONE_RESIDENCY              #   (reuses the warm-up gate, which the reboot reset to CLONE_WARMUP)
    add r10, r10, r11
    sw r10, CLONE_WARMUP
    lw r2, RAY_QUEUE_HIGH
    setmembits r2
    lw r3, RAY_QUEUE_LOW
#AI[244f]     add r4, r3, 12
#AI[244f]     atomadd_d r5, r4, 1                  # my ticket
#AI[244f] CLONE_REG_TICKET:
#AI[244f]     lw_d r6, r3, 16
#AI[244f] #AI[218]     bne r6, r5, CLONE_REG_TICKET, true
#AI[244f]     beq r6, r5, CLONE_REG_TICKET_GOT, true   # AI [218] (Alex): 3 switchctx between ticket reads (was a bare lw_d/bne spin: X15 24M stack-4 reads per 1M cyc)
#AI[244f]     switchctx
#AI[244f]     switchctx
#AI[244f]     switchctx
#AI[244f]     beq r15, r15, CLONE_REG_TICKET, true
#AI[244f] CLONE_REG_TICKET_GOT:
#AI[244f]     add r4, r3, 20
#AI[244f]     add r6, r14, -8192
#AI[244f]     atomadd_d r7, r4, r6                 # writer lock
#AI[244f] CLONE_REG_WRITER:
#AI[244f]     lw_d r7, r4, 0
#AI[244f]     bne r7, r6, CLONE_REG_WRITER, true
CLONE_REG_JOIN:                          # AI [244f]: joins no longer queue on the owner-list ticket. Y11 2M: 3,153 recruits of node 6083
    add r4, r3, 20                       #   sat in CLONE_REG_TICKET (ctx 0) for millions of cycles, unregistered and idle, because every
    lw_d r7, r4, 0                       # AI [248] (Alex): fix A. Peek first: while a leaver holds the word (negative) a joiner backs
#AI[285]bgt r14, r7, CLONE_REG_BACKOFF, true #   off WITHOUT touching it. Y13: ~2,500 joiners doing +1/-1 kept the word at -8192 + ~1,200,
    bgt r14, r7, CLONE_REG_BACKOFF, false  # AI [285] (Alex): hint true -> false (taken 4.4% of 4017, Y36 6-18M)
                                         #   so the leaver waiting for exactly -8192 never got it (6338 frozen from <4M to 10.8M, ~4,150 cores).
    atomadd_d r7, r4, 1                  #   join and leave was serialized. A join now holds the lock word SHARED (+1, like the old readers);
    blte r14, r7, CLONE_REG_IN, true     #   a leaver still takes the ticket and the exclusive -8192 and waits for joiners to drain, so the
    atomadd_d r7, r4, -1                 #   leave swap never races a join. old < 0: a leaver holds it: back off and retry.
CLONE_REG_BACKOFF:
    jmp r13, RELAX                  # relax()
    beq r15, r15, CLONE_REG_JOIN, true
CLONE_REG_IN:
    add r4, r3, 24
    atomadd_d r7, r4, 1                  # old owner_count = my slot index
     sw r7, CLONE_MY_SLOT                 # remember where I registered (O(1) leave fast path)
    sll r7, r7, 1
    add r7, r7, r3
    srl r8, r15, 4
    sh_d r8, r7, 28                      # core_slots[index] = me
    lw r7, SLOT_IDX_HIGH                 # AI [267] (Alex): SLOT_IDX[me] = my index, while I still hold the lock word shared (a leaver
    setmembits r7                        #   waits for joiners to drain, so nobody can swap me before this is written)
    lw r7, SLOT_IDX_LOW
    sll r4, r8, 2
    add r7, r7, r4
    lw r4, CLONE_MY_SLOT
    sw_d r4, r7, 0
    lw r7, RAY_QUEUE_HIGH
    setmembits r7
    lw r5, CLONE_MY_SLOT                 # AI [234] (Alex): old owner count. I am the first owner of an ownerless queue: its waiting
#AI[285]bne r5, r14, CR_INF_DONE, true       #   rays were taken out of the in-flight count when they landed there (NO_OWNER): add them
    bne r5, r14, CR_INF_DONE, false  # AI [285] (Alex): hint true -> false (taken 46.7% of 3834, Y36 6-18M)
    lw_d r5, r3, 8                       #   back atomically, under the writer lock (r3 = my queue base, membits = my queue)
#AI[285]blte r5, r14, CR_INF_DONE, true
    blte r5, r14, CR_INF_DONE, false  # AI [285] (Alex): hint true -> false (taken 0.0% of 2045, Y36 6-18M)
    lw r2, RAYS_IN_FLIGHT_HIGH
    setmembits r2
    lw r4, RAYS_IN_FLIGHT_LOW
    atomadd_d r15, r4, r5
    lw r2, RAY_QUEUE_HIGH
    setmembits r2
CR_INF_DONE:
    lw r2, EMERGENCY_QUEUE_HIGH          # AI [95]: node occupied again: clear its emergency flag. AI [162]: under the writer lock
    setmembits r2
    lw r4, ROOT_NODE_ID
    sll r4, r4, 2
    lw r5, EMERG_FLAG_LOW
    add r4, r4, r5
    sw_d r14, r4, 0
    lw r2, RAY_QUEUE_HIGH
    setmembits r2
#AI[244f]     add r4, r3, 20
#AI[244f]     atomadd_d r7, r4, 8192               # release the writer lock
#AI[244f]     add r4, r3, 16
#AI[244f]     atomadd_d r7, r4, 1                  # now_serving++
    add r4, r3, 20
    atomadd_d r7, r4, -1                 # AI [244f]: drop my shared hold (no ticket was taken, so now_serving stays)
CLONE_REG_DONE:
    intena 32
    intena 34
    intena 35
    intena 36
    setctx 16
    relinquish true
    and r14, r14, 0                      # AI [115] (Alex): context 15 is a dedicated interrupt context: it only yields, so every
    and r2, r15, 0xF                     #   request on pipes 32/33/34 is answered within a round of context switches, even when all
    xor r2, r2, 15                       #   workers spin without yielding (run 84 stall). Workers keep 32/33 as before.
    beq r2, r14, IRQ_CTX, false
    intdis 34                            # AI [115]: clone requests (34) are served by context 15 only (context 0 enabled it above)
    intdis 35                            # AI [162]: recruit requests (35) are served by context 15 only
    intena 36                            # AI [184] (Alex): core-list index updates (leaf: mailbox 36 only)
    intena 32                            # AI [362] (Alex): every worker takes NoC ray deliveries (pipe 32) from the start. Enables are per
                                         #   context and `relinquish true` copies only the PC, so contexts 1-14 had none until their first send
    and r14, r14, 0
    # ray_base = self.ray_array_base;
    add r1, r14, RAY_ARRAY

    and r2, r15, 0xF
    # ray_array_index = self.thread_id << 6;
    sll r2, r2, 6

    # ray = ray_base + index
    add r0, r1, r2
    lw r1, ROOT_NODE_ADDRESS
    # *(ray + 63) = 0;
#AI[232] add r1, r1, 0   AI [232] (Alex): never taken / no-op, removed
    sb r14, r0, 63

    beq r15, r15, ray_done, true

JUMP_TO_RAY_EAT_INTERRUPT:
jmp r15, EAT_RAY_INTERRUPT
JUMP_TO_SWITCH_ROLES_INTERRUPT:
jmp r15, NOC_GEO_SEND_INTERRUPT  # AI [102]
JUMP_TO_RECRUIT_INTERRUPT:               # AI [162]
jmp r15, RECRUIT_INTERRUPT
JUMP_TO_SLOT_UPD_36:                     # AI [184]
jmp r15, SLOT_UPD_INTERRUPT_36
FOUND_LEAF_CORE_INDEX_FOR_BRANCH:
.data 0
SRAM_NODE_ALLOC_PTR:     
.data 0
NODE_ARRAY_TOP:         
.data 17152                  # AI [102]: was 16128 (64KB SRAM; room for the NoC clone routines)
BRANCH_START_OF_GEO:     
.data 17152                  # AI fix [102]: must equal NODE_ARRAY_TOP (the leaf DFS always recurses the node at this address)
EAT_RAY_MASK:            
.data 0x0001FFFF
TWO:                     
.data 0x40000000
NEG_MAX:                 
.data 0x80000000
ONE:                    
.data 0x3F800000
HALF:                                    # AI [205]: for INV_SQRT
.data 0x3F000000
ONE_POINT_FIVE:                          # AI [205]: for INV_SQRT
.data 0x3FC00000
LIGHT_INTENSITY:                         # AI [205] (Alex): CUDA lights.txt intensity (not in the repo: 1.0 assumed); scales every light
.data 0x3F800000
MAX_RAYS:              
.data 58982400
REBOOT_AT:                               # AI [293] (Alex): end-of-frame reboot threshold = MAX_RAYS - 5000 (RAYS_COMPLETED units)
.data 58977400
NUM_PIXELS:                              # AI [163]: 2560 * 1440
.data 3686400
FP_COLOR_MAX:                            # AI [163]: largest float below 2.0 (final-pass clamp)
.data 0x3FFFFFFF
EPSILON:                
.data 0x38D1B717
EMERGENCY_QUEUE_HIGH: 
.data 0
EMERGENCY_QUEUE_LOW: 
.data 62000000
SLOT_IDX_HIGH:                           # AI [267] (Alex): SLOT_IDX[core] table: u32 per core, stack 4 at 1_540_000_000
.data 2
SLOT_IDX_LOW:
.data 1540000000
TILE_QUEUE_HIGH: 
.data 3                                  # AI [161] (Alex): tile queue on stack 6 (was stack 0, low 62000000)
TILE_QUEUE_LOW: 
.data 1500000000                         # AI [161]
RAY_RESULT_HIGH: 
.data 0
RAY_RESULT_LOW: 
.data 170000000
FRAME_BUF_HIGH: 
.data 0
FRAME_BUF_LOW: 
.data 200000
NODE_ARRAY_HIGH: 
.data 0
NODE_ARRAY_LOW: 
.data 2147483648
DIV_TABLE_HIGH: 
.data 0
DIV_TABLE_LOW: 
.data 2000200000                # AI [152]: per-stack copy (was 61000000 on stack 0); bit 31 set at boot
INV_SQRT_TABLE_HIGH: 
.data 0
INV_SQRT_TABLE_LOW: 
.data 2000000000                # AI [152]: per-stack copy (was 100000 on stack 0); bit 31 set at boot
CLONE_WARMUP:                            # AI [84]: cycles before any core may register as idle
.data 400000
NACK_NO_IDLE:                            # AI [192] (Alex): after sending a recruit NACK, no idle registration for this many cycles
.data 300000   # AI [242] (Alex): no idle registration for 300K (was 500K) after sending a recruit NACK
NACK_TIMEOUT:                            # AI [193] (Alex): drain give-up / untaken recruit target -> NACK after this many cycles (was IDLE_WINDOW 50K)
.data 150000   # AI [239] (Alex): drain/flush and untaken-recruit-target timeout 50K -> 150K
EMERG_MIN_RAYS:                          # AI [95]: an ownerless queue goes on the emergency queue above this many rays
.data 127                                # AI [162] (Alex): an ownerless queue goes on the emergency queue once it holds >= 128 rays (half full); smaller ones wait for the sweep
EMERG_FLAG_LOW:                          # AI [95]: per-queue on-emergency-queue flags, stack 0, + q*4
.data 63500000
EMERG_TEMPLATE_LOW:                      # AI [95]: per-queue boot template {q, is_branch<<31 | node}, stack 0, + q*8 (main.rs)
.data 63600000
CLONE_TGT:                               # AI [162]: clone target. bit 30 | requester core*16+ctx = recruit request (context 15),
.data 0                                  #   bit 29 | q = emergency node in hand, bit 28 = emergency queue (pop only once the switch is certain)
PARKED:                                  # AI [286] (Alex): 1 = parked in the idle reserve (downloaded: 0 after a reboot)
.data 0
CLONE_TGT_TIME:                          # AI [162]: cycle a recruit target was set (context 15 NACKs it after IDLE_WINDOW if context 0 never takes it)
.data 0
CLONE_TAKEN:                             # AI [162]: context 0 (take) vs context 15 (timeout): old value 0 wins
.data 0
CLONE_BUSY:                              # AI [162]: the clone slot: old value 0 wins (context 15 recruit, context 0 emergency); the holder writes 0
.data 0
REQ_ACTIVE:                              # AI [162]: a context of this core is recruiting (blocks for the reply); no switching meanwhile
.data 0
NL_NEXT:                                 # AI [198]: next sample cycle (per core; downloaded, so a clone boot resets the controller)
.data 0
NL_WANT_REQ:                             # AI [198]: context 15 decided to ask for help; the next worker in ray_done sends it
.data 0
PUSH_WAIT:                               # AI [244] (Alex): contexts of this core inside a DRAM queue push (ticket taken, not yet published)
.data 0
POLL_EMPTY_TS:                           # AI [258] (Alex): cycle of this core's last empty DRAM queue poll (downloaded: 0 at boot)
.data 0
POLL_WIN:                                # AI [258]: current empty-poll back-off window (0, 64, 128, ... 1024)
.data 0
PULL_T1:                                 # AI [231] (Alex, Y1): time of the full pull two before the last one (0 = none)
.data 0
PULL_T2:                                 # AI [231]: time of the last full pull
.data 0
FWD_CNT:                                 # AI [231]: forward requests received this decision window (EAT_RAY interrupts)
.data 0
Y1_PULL_WIN:                             # AI [231]: 3 full pulls within this many cycles = busy
.data 50000
Y1_REJ_WIN:                              # AI [231]: 3 rejects within this many cycles = busy
.data 75000
NL_SAMPLE_INT:                           # AI [198] (Alex): cycles between samples
.data 50000          # AI [231] (Alex, Y1): one decision per 50K window (was 16384 x NL_DECIDE_N 4)
BR_CNT_LOW:                              # AI [198b]: the chip-wide branch-core counter (stack 0), as in the branch firmware
.data 1700000000
EMERG_POLL_NEXT:                         # AI [162]: next cycle a registered idle core looks at the emergency queue
.data 0
EMERG_POLL_WINDOW:                       # AI [162]
.data 5000
LSW_NEXT:                                # AI [211]: next cycle of this core's leaf-sweep look
.data 0
LSW_WINDOW:                              # AI [211]: cycles between leaf-sweep looks
.data 20000
LSW_STREAK:                              # AI [211]: consecutive looks with my queue empty and no ray held
.data 0
LSW_MIN:                                 # AI [211]: looks needed before a core leaves its node (10 x 20K = 200K cycles empty)
.data 10
LSW_CURSOR_LOW:                          # AI [211]: stack 0 {cursor, node count}, shared with the branch sweep (SWEEP_CURSOR_LOW)
.data 62040000
LSW_NODE_TABLE_LOW:                      # AI [211]: stack 0 node table: queue (high, low) per node (branch NODE_ID_TABLE_LOW)
.data 63070000
RECRUIT_ACK:                             # AI [162]: recruit reply on the requester's 16 + ctx; NACK = ACK + 1
.data 0xE0000011
RECRUIT_NACK:
.data 0xE0000012
IDLE_TREE_BASE:                          # AI [162]: idle-tree leaf queue q: stack (q bits) offset 1.6 GB + q * 8 KB: head(0) tail(4) count(8), slots {u16 core, u16 valid} from +20
.data 1600000000
CLONE_MY_SLOT:                        # cached core_slots index of this core (O(1) leave fast path)
.data 65535                               # AI [125]: 65535 = unknown (positive, so the index < owner_count check rejects it)
LEAF_GEO_END:                            # AI [102]
.data 0
NOC_CLONED:                              # AI [102]: 1 = this boot received its geometry over the NoC
.data 0
NOC_GS_BUSY:                             # AI [102b]: a context of this core is streaming geometry to a clone
.data 0
NOC_MAGIC:                               # AI [102d]: handshake reply OFFER; +1 = REFUSE, +2 = BUSY (tag 0xE...)
.data 0xE0000001
NOC_RX_TIMEOUT:                          # AI [102]: cycles a NoC clone waits for its source's offer before downloading from DRAM
.data 100000
CLONE_SRC_LOW:                           # AI [102]: per-core NoC clone source (core + 1), stack 0, + core*4
.data 64000000
POSTED_LOW:                              # AI [278] (Alex): POSTED[core] table, stack 0, + core*4: 1 while the core has an entry on a busy ring
.data 63800000                           #   (the old per-node CLONE_REQ_CD table space, unused since [244])
CLONE_REQ_COOLDOWN:                      # AI [100]: cycles between clone requests from one node (run 70: 100000 starved hot nodes)
.data 50000          # AI [231] (Alex, Y1): per-core cooldown 50K (was 200K), so the 50K / 75K busy rules can repeat
CLONE_RESIDENCY:                         # AI [100]: cycles after a clone reboot before the core may register as idle
.data 500000          # AI [136]: was 300000 (memory model: slower ops; fewer join/leave cycles)
CLONE_MIN_OWNERS:                        # AI [72]+[95]: minimum owners a leaf keeps when a core donates itself (0: leaves may empty)
.data 0
RAYS_IN_FLIGHT_HIGH:                     # AI [163] (Alex): rays in flight, stack 2 (as branch)
.data 1
RAYS_IN_FLIGHT_LOW:
.data 50000016
RAYS_COMPLETED_HIGH: 
.data 3                                  # AI [161] (Alex): RAYS_COMPLETED on stack 7 (was stack 0, low 168000000)
RAYS_COMPLETED_LOW: 
.data 3647483648                         # AI [161]: bit 31 + 1_500_000_000
PIXEL_DONE_HIGH:
.data 0
PIXEL_DONE_LOW:
.data 168000004             # DO NOT INCLUDE LINES BELOW THIS AS PULLED FROM DRAM
RAY_ARRAY: 
.data(256) 0
RAY_QUEUE_HEAD: 
.data 0
RAY_QUEUE_TAIL: 
.data 0
RAY_QUEUE_CNT: 
.data 0
RAY_QUEUE_ENTRIES: 
.data(516) 0                             # AI [162]: was 1024 words. The ring uses 16 slots (1024 bytes) plus `used` at RAY_QUEUE_HEAD + 2072; 516 words still cover it. Frees 2 KB for code.
DFS_STACK: 
.data(256) 0
RAY_TRIANGLE_REG_SPILL: 
.data(256) 0
PREVIOUSLY_IDLE: 
.data 0
LOCAL_QUEUE_FLUSHING:   
.data 0
VERTEX_ARRAY_BASE:       
.data 0
INDEX_ARRAY_BASE:        
.data -1
ROOT_NODE_ADDRESS:
.data -1
EAT_RAY_RETURN_ADDR:
.data(16) -1
EAT_GATE_32:                             # AI [388] (Alex): mailbox 32 gate (0 = free; the old-value-0 atomadd wins)
.data 0
EAT_GATE_33:                             # AI [388]: mailbox 33 gate
.data 0
SU36_GATE:                               # AI [388]: mailbox 36 gate
.data 0
DONE_POLL_CNT:                           # AI [135]: idle passes since the last RAYS_COMPLETED poll
.data 0
CLONE_WARMUP_DONE:                       # AI [136c]: 1 once this core has seen 1000 completed rays (not downloaded: 0 at power-up)
.data 0
CLONE_NEXT_REQ:                          # AI [137]: cycle of this core's next allowed clone request (not downloaded: 0 at power-up)
.data 0
REJ_LAST_TS:                             # AI [143]: cycle of this core's last NoC full-reject (not downloaded: 0 at power-up)
.data 0
REJ_CNT:                                 # AI [143]: rejects in the current streak (each within IDLE_WINDOW of the previous)
.data 0
