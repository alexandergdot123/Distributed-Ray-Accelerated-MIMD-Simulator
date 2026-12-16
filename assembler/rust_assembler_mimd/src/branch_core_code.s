.org 0x2C //TODO

# 0x196C <- 6508 bytes append to the end
# 15372 - 6508 = 8864

# ***RAY is R0, NODE is R1, R15 is reserved for context info and others**
    # initialize_core();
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
beq r15, r15, download_bvh_tree, false  # AI [183b]: KEEP. Entry point: the bootloader jumps to 0x44 (START_OF_DOWNLOADING_MORE_CODE), not 0x2C. [183] removed it (X1 crashed at 74,575: core ran into the next code and yielded holding getowner)   AI [285] (Alex): hint true -> false (taken 14.6% of 5452, Y36 6-18M)

start_ray_traversal:
    # AI [SL] stackless traversal (STACKLESS_TRAVERSAL_PLAN.md): ray byte 62 = entry direction into node r1:
    #   0 = from the parent (test this node), 1 = back from the left child (go right), 2 = back from the right child (go up).
    #   Words 44 and 48 (old visited bitfields) are no longer used.
    yield r8                        # r8 = scratch for yield
    and r14, r14, 0
    lbu r2, r0, 62                   # r2 = entry direction (byte 62, was the depth byte)
    and r7, r7, 0
    beq r2, r7, DO_AABB, true       # from the parent: test this node
    add r3, r7, 1
    bne r2, r3, SL_ASCEND, false  # from the right child: both subtrees done, go up   AI [285] (Alex): hint true -> false (taken 48.2% of 282974908, Y36 6-18M)
    sb r7, r0, 62                   # from the left child: enter the right child from its parent
    lhu r1, r1, 26                  # r1 = node->right_child
    beq r15, r15, start_ray_traversal, true
SL_ASCEND:                          # leave node r1 upward (miss, or both children done). Clobbers r6, r7.
    lbu r6, r1, 30                  # r6 = node->is_right
    add r6, r6, 1                   # 1 = back from the left child, 2 = back from the right child
    sb r6, r0, 62
    lhu r6, r1, 28                  # r6 = node->parent
    or r7, r7, 0xFFFF
    srl r7, r7, 16                  # r7 = 0x0000FFFF
    beq r6, r7, COMPLETE_RAY, false # no parent: the global root is finished
    add r1, r6, 0
    beq r15, r15, start_ray_traversal, true
DO_AABB:
    # int hit = AABB_Intersect(node, ray);
    # TODO ask alex abt function call protocl\ol
    jmp r8, AABB_INTERSECT 
AABB_INTERSECT_RETURN:             
    # ASSUME r11 CONTAINS INFO FROM FUNCTION
    # if (hit)
#AI[228] beq r11, r7, AABB_MISS, true
    bne r11, r7, AABB_MISS, false  # AI [228]: AABB_INTERSECT now returns r11 = 1 on miss (see AABB_INTERSECT)   AI [285] (Alex): hint true -> false (taken 42.5% of 323707366, Y36 6-18M)

    # if (node->tri_count == 0) <- ASSUME RAY -> TRI_INDEX
    ; beq r6, r7, IS_INTERNAL_NODE, true
    ; beq r15, r15, IS_LEAF_NODE, true

IS_INTERNAL_NODE:
    # AI fix: ray_depth++ moved to TRAVERSE_OWN_CHILD so forwarded rays carry the stub's own depth

    # if (node->core_owner != 0xFFFF)
    lw r6, r1, 36                  # r6 = node->dram_queue 
    or r7, r7, 0xFFFF
    beq r6, r7, TRAVERSE_OWN_CHILD, true   # owner == 0xFFFF means we own it
    lw r14, RAY_QUEUE_LOW
#AI[288]    beq r6, r14, TRAVERSE_OWN_CHILD, false
    bne r6, r14, OWN_CHILD_HI_NO, true   # AI [288] (Alex): queue addresses are 33 bits. Equal low 32 bits is not enough (stacks 1/3,
    lhu r6, r1, 40                       #   5/7, 0/2 and 4/6 share them): also compare the high bits (node +40 vs RAY_QUEUE_HIGH)
    lw r14, RAY_QUEUE_HIGH
    beq r6, r14, TRAVERSE_OWN_CHILD, false
OWN_CHILD_HI_NO:
    and r14, r14, 0
    add r13, r14, 128               # AI fix: ray->leaf_node_starting_point = 128 (receiver starts at its treelet root)
    sw r13, r0, 40
    and r13, r13, 0
    add r13, r13, -1

    lw r12, r1, 44                  # r12 = node->node_id TODO confirm offset
    or r13, r13, 0xFFFF
    lh r6, r1, 34                  # r6 = node->core_owner
    beq r6, r13, REJECT_PATH, false
    srl r9, r15, 4                  # AI [154] (Alex): r9 = my core id. A cached owner can be this core itself (a NoC clone copies the
    beq r6, r9, REJECT_PATH, false  #   donor's core_owner caches, and the donor may have cached the core that later became its clone;
                                    #   B5 crashed at 6.06M sending a request to itself): treat it as no cached owner (DRAM path re-caches)
    # uint32_t is_thread_odd = self.thread_id & 1;
    # is_thread_odd += 32;
    # disable_interrupts(is_thread_odd)
    and r10, r15, 0xF               # r10 = thread_id
    and r11, r10, 1                 # r11 = is_thread_odd
    add r11, r11, 32                 

    # disable_interrupts(is_thread_odd);
    intdis r11         

    # uint32_t request_word = (node->node_id << 17) | self.thread_id;

    sll r12, r12, 17
    or r12, r12, r15                # r12 = request_word

    # send_packet(request_word, node->core_owner, 32);

    sendflit r12, r6, 32            # TODO confirm notation w/ Alex

# uint32_t sent = 0;
    and r3, r3, 0                   # r3 = sent = 0

SEND_RAY_LOOP:
    # uint32_t msg_available = nb_recv(self.thread_id + 16);
#AI[384] switchctx 16                    # AI [377] (Alex): sleep 16 cycles (reply poll: kept short)
    switchctx 64                         # AI [384] (Alex: only N changes): reply poll 64 (was 16): fewer polls per forwarded ray
    and r7, r7, 0
    and r10, r15, 0xF               # r10 = thread_id
    add r11, r10, 16                # r11 = thread_id + 16
    nonblock r12, r11               # r12 = msg_available
    beq r12, r7, CHECK_DATA_MAILBOX, true   # r7=0, nothing on shallow mailbox

    # uint32_t msg = blocking_receive(self.thread_id + 16);
    block r12, r11                  # r12 = msg
    srl r9, r12, 31                 # AI [113]: a late NoC-clone handshake word (bit 31) in my response mailbox: skip it
    bne r9, r7, CHECK_DATA_MAILBOX, false  # AI [285] (Alex): hint true -> false (taken 0.0% of 18038489, Y36 6-18M)

    # uint32_t header = msg >> 24;
    srl r9, r12, 24                # r13 = header

    # if (header == ack_ray)  -- ack_ray = 5
    and r11, r11, 0
    add r11, r11, 5                 # r11 = 5 (ack_ray)
    bne r9, r11, REJECT_PATH, false  # AI [285] (Alex): hint true -> false (taken 1.4% of 18039249, Y36 6-18M)

    # ACK path: for (i = 0; i < 16; i++) send_packet(ray[i], core_owner, mailbox)
    lhu r6, r1, 34                  # r6 = node->core_owner
    srl r10, r12, 4
    sll r10, r10, 19
    srl r10, r10, 13
    and r11, r12, 0xF               # r11 = dest mailbox from ack msg low nibble
#AI[232] add r11, r11, 0                 # AI fix: data goes to the 16-deep data mailbox (thread_id), not 16+thread_id (1-deep response mailbox)   AI [232] (Alex): never taken / no-op, removed
    or r10, r10, r11
    add r8, r0, 0                  # r13 = ray base ptr
    and r14, r14, 0                 # r14 = i = 0
RAY_SEND_LOOP:
    lw r9, r8, 0                   # r9 = ray word i
    sendflit r9, r10            # send word to core_owner on mailbox
    add r8, r8, 4                 # r13 += 4 (next word)
    add r14, r14, 1                 # i++
    and r11, r11, 0
    add r11, r11, 16                # r11 = 16
    bgt r11, r14, RAY_SEND_LOOP, true   # loop while i < 16
    sb r7, r0, 63                   # ray->active_ray = 0  (r7=0)
    and r3, r3, 0
    add r3, r3, 1                   # r3 = sent = 1
    beq r15, r15, CHECK_DATA_MAILBOX, true

REJECT_PATH:
    # push ray to DRAM queue
    lhu r8, r1, 40                  # r8 = node->queue_high_bit_addr
    setmembits r8                   # set address bits to reach node's DRAM stack
    lw r9, r1, 36                   # r9 = node->queue_low_bit_addr
    and r7, r7, 0
    # AI [178] (Alex): per-slot sequence ring. No reservation counter: the producer takes a tail ticket t (a byte offset, +64 per
    #   ray) and waits until its slot's seq (word 11 = byte 44, the ray's check_left, which nothing reads) equals t, i.e. the
    #   ray of the previous lap has been taken. Waits only when the ring is full. Publishes with seq = t + 1, then count++.
    add r9, r9, 4                   # r9 = &tail
    atomadd_d r8, r9, 64            # r8 = t = old tail (r8 is free after setmembits)
    add r10, r7, PUSH_WAIT          # AI [244] (Alex): rule 2: count my contexts inside a push (r7 = 0 here)
    atomadd r10, r10, 1
    and r10, r8, 0x3FFF             # r10 = t & 0x3FFF (ring mask)
    add r11, r9, 16224              # r11 = queue base + 16228 (start of ray slots)
    add r11, r11, r10               # r11 = slot = slots + (t & mask)
WAIT_FOR_SLOT_TO_OPEN:
    lw_d r10, r11, 44               # r10 = slot.seq
    beq r10, r8, SLOT_IS_MINE, true # seq == t: the slot is free for this lap
#AI[200b]     switchctx                            # AI [200] (Alex): two more switches before the next re-read (5 total with relax()): X9 producers
#AI[200b]     switchctx                            #   waiting on full stack-4 rings re-read slot.seq ~187M times by 7.0M and saturated stack 4's links
    jmp r10, RELAX3_R10                  # AI [200b] (Alex): relax() twice before the next re-read of slot.seq (6 switchctx; was one relax(),
    jmp r10, RELAX3_R10                  #   [200]'s two extra switchctx replaced by this second call)                   # AI [179]: relax() = 3 switchctx (shared, saves SRAM: the image must end below the node table at 19968)
    beq r15, r15, WAIT_FOR_SLOT_TO_OPEN, true
SLOT_IS_MINE:
    sw r8, r0, 44                   # AI [178]: ray word 44 (check_left, unused) = t, so the copy below leaves seq at t

    add r9, r0, 0                  # r13 = ray base ptr
    and r14, r14, 0                 # r14 = i = 0
RAY_DRAM_WRITE_LOOP:
    lw r10, r9, 0                  # r10 = ray word i
    sw_d r10, r11, 0                # write to DRAM slot
    add r9, r9, 4                 # r13 += 4
    add r11, r11, 4                 # r11 write_addr += 4
    add r14, r14, 1                 # i++
    and r12, r12, 0
    add r12, r12, 16                # r12 = 16
    bgt r12, r14, RAY_DRAM_WRITE_LOOP, true   # loop while i < 16

    add r8, r8, 1                   # AI [178] (Alex): publish: store seq = t + 1 (r11 = slot + 64 after the copy)
    sw_d r8, r11, -20               #   (after the 16 stores, same target: in order)
    lw r9, r1, 36                   # r9 = queue_low_bit_addr (reload)
    add r9, r9, 8                   # AI [178]: r9 = &count
    atomadd_d r15, r9, 1            # announce: count++ (count = published rays not yet claimed)
    add r10, r7, PUSH_WAIT          # AI [244]: published: this context leaves the push (r7 = 0)
    atomadd r10, r10, -1
    add r9, r9, 12                  # r9 = &lock field (offset 20 from queue base)

ENSURE_NO_WRITERS:                  # AI [221] (Alex): no reader lock any more. Readers pick an owner from (owner_count, core_slots) at any
                                    #   time; only writers (join / leave) serialize, on the owner-list ticket they already take. A pick that
                                    #   races a leave can return the leaver (it rejects; the ray is already in the DRAM queue) or a stale
                                    #   slot, so the picked id is range-checked (<= 8191) below.
#AI[221] and r11, r11, 0                 # r11 = 0
#AI[221] lw_d r10, r9, 0                 # AI fix [66]: peek first (test-and-test-and-set). Blind +1/-1 retries from many readers kept the lock
#AI[221] bgt r11, r10, ENW_RETRY, true   #   off -8192 forever, so a writer (clone joining / donor leaving an owner list) never got in: the cloning freeze
#AI[221] atomadd_d r10, r9, 1            # r10 = old lock value, increment
#AI[221] blte r11, r10, SKIP_UNDO_LOCK, true   # old val >= 0 means no writer held it
#AI[221] atomadd_d r11, r9, -1           # undo our increment
#AI[221] switchctx                               # AI [176] (Alex): back off between far re-reads. Restored in the [179] review ([178] had dropped it)
#AI[221] switchctx
#AI[221] switchctx
#AI[221] beq r15, r15, ENSURE_NO_WRITERS, true        # retry claim

    lw_d r10, r9, 4                 # r10 = core_owner_count
    beq r10, r7, NO_OWNER, false  # r7=0, no owners   AI [285] (Alex): hint true -> false (taken 37.6% of 709513, Y36 6-18M)

    # pick owner round-robin: idx = (core_id ^ clock) % core_owner_count
    getclk r11                      # r11 = clock
    srl r12, r15, 4                 # r12 = core_id
    #Adjusted because self was selected, so now cannot pick self
    xor r14, r12, r11               # r12 = core_id ^ clock = raw idx
    lhu r11, r1, 42                 # r13 = node->prev_index
    bne r14, r11, SKIP_BUMP, true
    #beq r12, r11, BUMP_IDX, true    # if idx == prev_idx, bump to avoid repeat
    #beq r15, r15, SKIP_BUMP, true
BUMP_IDX:
    add r14, r14, 1                 # r12 = idx + 1
SKIP_BUMP:
    mod r14, r14, r10               # r12 = idx % core_owner_count
    sh r14, r1, 42                  # node->prev_index = idx
    sll r14, r14, 1                 # r12 = idx * 2 (uint16 slots)
    add r9, r9, r14                 # r9 = &core_slots[idx]
    and r14, r14, 0
    lh_d r11, r9, 8                # r10 = core_to_cache (core_slots at +28 from lock field)
    srl r10, r11, 13                # AI [221] (Alex): only a core id 0..8191 is a valid pick (lh_d sign-extends, so 0xFFFF fails too);
    bne r10, r7, NO_OWNER, false  # anything else (a slot read mid-leave) falls back like a self-pick (r7 = 0, r10 is reloaded there)   AI [285] (Alex): hint true -> false (taken 0.0% of 442510, Y36 6-18M)
    beq r11, r12, NO_OWNER, false  # if picked self, fall back   AI [285] (Alex): hint true -> false (taken 0.0% of 442510, Y36 6-18M)
    sh r11, r1, 34                  # node->core_owner = core_to_cache
    beq r15, r15, SKIP_EMERGENCY_ENQUEUE, true

NO_OWNER:
    and r11, r11, 0
    add r11, r11, 0xFFFF            # r11 = 0xFFFF
    sh r11, r1, 34                  # node->core_owner = 0xFFFF
    lw r9, r1, 36                   # AI [95] emergency-queue producer (re-enabled). r9 = queue base (membits are still this queue's)
    lw_d r10, r9, 24                # owner_count
    bne r10, r7, SKIP_EMERGENCY_ENQUEUE, false  # owners exist (self-pick fallback): nothing to do   AI [285] (Alex): hint true -> false (taken 0.0% of 267003, Y36 6-18M)
    lw r11, r1, 44                  # AI [234] (Alex): a ray that lands in an OWNERLESS queue leaves the in-flight count (-1); the core
    srl r11, r11, 13                #   that later takes the queue over adds its waiting rays back (leaf CLONE_REG). Stranded rays no
    bne r11, r7, NO_OWNER_NOSUB, false  # longer use up the 150K budget. Not for an imported branch stub (node_id + 8192): its receiver   AI [285] (Alex): hint true -> false (taken 0.0% of 266993, Y36 6-18M)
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
    jmp r10, RELAX3_R10                   # AI [179]: relax() = 3 switchctx (shared, saves SRAM: the image must end below the node table at 19968)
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
#AI[221] lw r9, r1, 36                   # r9 = queue_low_bit_addr
#AI[221] add r9, r9, 20                  # r9 = &lock field
#AI[221] atomadd_d r11, r9, -1           # release lock (decrement back)
    sb r7, r0, 63                   # ray->active_ray = 0  (r7=0)
    and r3, r3, 0
    add r3, r3, 1                   # r3 = sent = 1

CHECK_DATA_MAILBOX:
    and r10, r15, 0xF               # r10 = thread_id
    nonblock r12, r10               # r12 = nb_recv(thread_id) -- data mailbox
    and r7, r7, 0
    beq r12, r7, CHECK_INTERRUPT_MAILBOX, true   # r7=0, nothing available

    add r13, r0, 0                 # r13 = slot ptr (starts at 0 = invalid sentinel)
    and r14, r14, 0                 # r14 = i = 0
DATA_RECV_LOOP:
    block r9, r10                   # r9 = ray_word from data mailbox
    sw r9, r13, 0                   # *slot = ray_word
    add r13, r13, 4                 # slot += 4
    add r14, r14, 1                 # i++
    and r11, r11, 0
    add r11, r11, 16                # r11 = 16
    bgt r11, r14, DATA_RECV_LOOP, true   # loop while i < 16
    and r14, r14, 0
    # *(slot - 16) = leaf_core_lookup_table->leaf_core_ptrs[leaf_node_index << 1]
    lw r9, r0, 40                   # r9 = ray->leaf_node_starting_point
    sll r9, r9, 1                   # r9 = leaf_node_index * 2 (uint16 array)
    add r11, r14, LEAF_CORE_LOOKUP_TABLE  # r11 = base address of lookup table in SRAM
    add r11, r11, r9                # r11 = &leaf_core_ptrs[leaf_node_index]
    lhu r9, r11, 0                  # r9 = leaf_core_data_addr
    sw r9, r13, -16                 # *(slot - 16) = leaf_core_data_addr
    and r13, r13, 0
    or r13, r13, 0xFFFF            # r13 = slot = 0xFFFF sentinel (low 16; full 32 not possible in imm)

CHECK_INTERRUPT_MAILBOX:
    beq r15, r15, DONE_WITH_INTERRUPT, true   # AI [146] (Alex): a sending context no longer polls 32/33 (it rejected every request it took).
                                    #   Context 15 (IRQ_CTX) and yielding workers serve them through EAT_RAY_INTERRUPT.

DONE_WITH_INTERRUPT:
    # if (sent == 1 && slot == 0xFFFFFFFF) goto ray_done
    # r3 = sent, check if sent == 1
    and r11, r11, 0
    add r11, r11, 1                 # r11 = 1
    bne r3, r11, SEND_RAY_LOOP, true    # if sent != 1 keep looping
    # check slot == 0xFFFFFFFF sentinel (r13 == 0xFFFF as 16-bit stand-in)
    and r11, r11, 0
    add r11, r11, 0xFFFF            # r11 = sentinel value
    bne r13, r11, SEND_RAY_LOOP, false  # if slot not sentinel keep looping   AI [285] (Alex): hint true -> false (taken 0.0% of 18496449, Y36 6-18M)
DECREMENT_PENDING:
    and r10, r15, 0xF               # r10 = thread_id
    and r11, r10, 1                 # r11 = thread_id & 1
    add r11, r11, 32                # r11 = interrupt mailbox index
    intena r11                      # disable interrupts
    and r14, r14, 0
    beq r15, r15, ray_done, true

TRAVERSE_OWN_CHILD:
    lbu r2, r1, 31                  # AI [B1]: tri_count != 0: a BVH leaf in the spine, test its triangles here
    and r7, r7, 0                   #   (r7 is -1 on the paths into here)
    bne r2, r7, BR_IS_LEAF_NODE, false
    and r2, r2, 0                   # AI [SL]: enter the left child from its parent
    sb r2, r0, 62
    lhu r1, r1, 24                  # r1 = node->left_child
    beq r15, r15, start_ray_traversal, true
BR_IS_LEAF_NODE:                            # AI [B1]: test a spine BVH leaf's triangles (same loop as the leaf firmware's IS_LEAF_NODE)
    lhu r2, r1, 32                          # r2 = tri_start (byte offset into the spine index list)
    lbu r3, r1, 31                          # r3 = tri_count
BR_TRI_LOOP:
    beq r15, r15, BR_triangle_intersect, true
BR_TRI_RETURN:                              # r0 = ray, r1 = node, r2/r3 kept by BR_triangle_intersect
    add r2, r2, 12                          # index records are 12 bytes
    lbu r5, r0, 61                          # light_id: shadow ray?
    and r4, r4, 0
    lw r6, r0, 56                           # hit triangle (-1 = none yet)
    beq r4, r5, BR_SHADOW_RAY_NOT_OCCLUDED, false  # AI [285] (Alex): hint true -> false (taken 34.7% of 21914146, Y36 6-18M)
    and r5, r5, 0
    add r5, r5, -1
    beq r5, r6, BR_SHADOW_RAY_NOT_OCCLUDED, true
    beq r15, r15, BR_SHADOW_RAY_OCCLUDED, true
BR_SHADOW_RAY_NOT_OCCLUDED:
    add r3, r3, -1
    bne r4, r3, BR_TRI_LOOP, true
    beq r15, r15, SL_ASCEND, true           # leaf done: leave it upward
BR_SHADOW_RAY_OCCLUDED:                     # AI [B1]: copy of the leaf SHADOW_RAY_OCCLUDED (result word = 1.0, then RAYS_COMPLETED++)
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
    lw r10, RAYS_IN_FLIGHT_HIGH         # AI fix [196]: this ray is done: rays in flight -1. This branch-triangle blocked-shadow exit
    setmembits r10                      #   (a shadow ray hits a triangle held by a branch core, [B1]) never decremented RAYS_IN_FLIGHT,
    lw r11, RAYS_IN_FLIGHT_LOW          #   unlike the leaf copy: X4 over-counted by ~139K at 9.13M (the counter read ~2x the real rays).
    atomadd_d r15, r11, -1

    # ray->active_ray = 0;
    and r7, r7, 0                   #r7 = 0
    sb r7, r0, 63                   # ray->active_ray = 0 (r7=0)

#AI[279]beq r15, r15, ray_done, true
#AI[Y34]beq r15, r15, RETIRED_DONE, true  # AI [279]: retired here
    beq r15, r15, ray_done, true        # AI [Y34]: [279] reverted
# AI [B1]: BR_triangle_intersect = the leaf firmware's triangle_intersect, labels renamed (BR_/BR_TI_). Clobbers r4-r14,
#   keeps r0-r3. Uses INDEX_ARRAY_BASE, VERTEX_ARRAY_BASE, RAY_TRIANGLE_REG_SPILL (64 B per context), EPSILON, RECIPROCAL.
BR_triangle_intersect: 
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
    beq r8, r12, BR_TRI_RETURN, false #I have 9, 10, and 12 available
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
    beq r6, r10, BR_TI_ELSE_1, false   # AI fix [87]: was bne, so det > 0 got the det < 0 test (reject u > 0) and vice versa:
                                                          #   every triangle was rejected (run 53: 1301 det checks, 0 past the u/v tests)
    fplt r6, r12, r10
    fplt r7, r8, r12
    or r6, r6, r7
    bne r6, r10, BR_TRI_RETURN, true
    beq r15, r15, BR_TI_END_1, true
BR_TI_ELSE_1:
    fplt r6, r10, r12
    fplt r7, r12, r8
    or r6, r6, r7
    bne r6, r10, BR_TRI_RETURN, false  # AI [285] (Alex): hint true -> false (taken 47.2% of 10633895, Y36 6-18M)
BR_TI_END_1:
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
    beq r13, r11, BR_TI_ELSE_2, true  # AI [285] (Alex): hint false -> true (taken 50.6% of 11109166, Y36 6-18M)
    fplt.32 r5, r7, r11
    fplt.32 r6, r8, r12
    or r5, r5, r6
    beq r5, r11, BR_TI_END_2, false  # AI fix [87]: was bne (continued when the v test FAILED, returned when it passed)   AI [285] (Alex): hint true -> false (taken 37.3% of 5491363, Y36 6-18M)
    beq r15, r15, BR_TRI_RETURN, true
BR_TI_ELSE_2:
    fplt.32 r5, r11, r7
    fplt.32 r6, r12, r8
    or r5, r5, r6
    beq r5, r11, BR_TI_END_2, false  # AI fix [87]: was bne (continued when the v test FAILED, returned when it passed)   AI [285] (Alex): hint true -> false (taken 28.8% of 5617802, Y36 6-18M)
    beq r15, r15, BR_TRI_RETURN, true
BR_TI_END_2:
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
    beq r9, r11, BR_TI_ELSE_3, false
    fplt.32 r6, r5, r6
    fplt.32 r7, r7, r5
    or r6, r6, r7
    beq r11, r6, BR_TI_END_3, true  # AI [285] (Alex): hint false -> true (taken 62.7% of 2046495, Y36 6-18M)
    beq r15, r15, BR_TRI_RETURN, true
BR_TI_ELSE_3:
    fplt.32 r6, r6, r5
    fplt.32 r7, r5, r7
    or r6, r6, r7
    beq r11, r6, BR_TI_END_3, false
    beq r15, r15, BR_TRI_RETURN, true
BR_TI_END_3:
    add r9, r8, 0
    jmp r10, RECIPROCAL
    fpmul.32 r5, r5, r9
    sw r5, r0, 36
    lw r6, INDEX_ARRAY_BASE         # AI fix: tri id is at INDEX_ARRAY_BASE + r2 (was `lw r6, r2, 0`, an absolute SRAM read into code)
    add r6, r6, r2
    lw r6, r6, 0
    sw r6, r0, 56
    beq r15, r15, BR_TRI_RETURN, true
AABB_MISS:
    beq r15, r15, SL_ASCEND, true   # AI [SL]: was: set the parent's visited bit, depth--, go to the parent
ray_done:                                # AI [115]: removed `intena 34` here ([102b]): context 15 serves NoC clone requests
    lbu r9, r0, 63                  # ray->active_ray
    and r7, r7, 0
    bne r9, r7, start_ray_traversal, false  # r7=0   AI [285] (Alex): hint true -> false (taken 0.0% of 227634964, Y36 6-18M)

    yield r8
    and r7, r7, 0  # AI fix: re-zero after yield (EAT_RAY_INTERRUPT may run at any yield and clobbers r4, r6-r14)
    and r14, r14, 0                 # AI [114]: every context drains again (was [94]: context 15 spawn-only, skipped the queues)
    lw r10, NL_WANT_REQ                  # AI [198] (Alex): context 15's controller asked for help: send the request from here (a worker
    beq r10, r14, RD_REJ_DONE, true      #   context passes ray_done after every ray, busy or not; context 15 must never block)
    sw r14, NL_WANT_REQ
    jmp r7, CLONE_REQUEST                # uses r9-r14 and the link only; returns with r14 = 0 and membits = RAY_QUEUE_HIGH
    and r7, r7, 0                        # r7 was the link: back to 0
RD_REJ_DONE:

    # check local ray queue
    and r10, r15, 0xF               # thread_id
    and r11, r10, 1                 # odd_thread
    and r12, r12, 0
    add r12, r12, 1036
    mul r11, r11, r12               # offset = odd_thread * 1036
    add r12, r7, LOCAL_RAY_QUEUE
    add r11, r11, r12               # offset += self.local_ray_queue
    add r12, r11, 0                 # AI fix [75] (redo of [49]): use the parity-selected queue. Before, every context drained the EVEN
                                    #   queue and rays delivered to the odd (receiver) local queue at +1036 were never taken: lost rays.

    lw r13, r11, 8                  # AI [270] (Alex): try_pop. count = slots claimed by a producer and not yet freed (published or
    blte r13, r7, no_rays_available, true  #   not): 0 means nothing to take. Each slot has a state word at +44 (the ray's unused
    add r12, r11, 12                #   check_left): 0 free, +1 producer claim, +64 published, +4096 consumer claim. A claim
    add r13, r11, 1036              #   wins only if atomadd returns the exact expected old value (0 / 65), else it is undone, so
LQ_POP_SCAN:                        #   racing claimers only cause false "full" / "empty", never a wrong slot. No wait on a slot.
    lw r9, r12, 44                  # peek the state (published and unclaimed = 65)
    add r5, r7, 65
    bne r9, r5, LQ_POP_NEXT, true
    add r10, r12, 44
    atomadd r9, r10, 4096           # try to claim
    beq r9, r5, LOCAL_SLOT_OK_B, true
    atomadd r9, r10, -4096          # lost the race: undo
LQ_POP_NEXT:
    add r12, r12, 64
    bgt r13, r12, LQ_POP_SCAN, true
    beq r15, r15, no_rays_available, true  # nothing published (a false "empty" is allowed)
LOCAL_SLOT_OK_B:                    # r12 = my slot

    # copy 16 words from local queue into ray slot r0
    lw r9, r12, 0 
    sw r9, r0, 0
    lw r9, r12, 4
    sw r9, r0, 4
    lw r9, r12, 8
    sw r9, r0, 8
    lw r9, r12, 12
    sw r9, r0, 12
    lw r9, r12, 16
    sw r9, r0, 16
    lw r9, r12, 20
    sw r9, r0, 20
    lw r9, r12, 24
    sw r9, r0, 24
    lw r9, r12, 28
    sw r9, r0, 28
    lw r9, r12, 32
    sw r9, r0, 32
    lw r9, r12, 36
    sw r9, r0, 36
    lw r9, r12, 40                  # AI fix: keep the queued ray's word 40 (was forced to 128, which also discarded a returning ray's marker)
    sw r9, r0, 40
    lw r9, r12, 44
    sw r9, r0, 44
    lw r9, r12, 48
    sw r9, r0, 48
    lw r9, r12, 52
    sw r9, r0, 52
    lw r9, r12, 56
    sw r9, r0, 56
    lw r9, r12, 60
    sw r9, r0, 60
    add r10, r12, 44                # AI [270]: free the slot: remove my claims (1 + 64 + 4096)
    atomadd r10, r10, -4161
    add r10, r11, 8                 # AI [270]: count-- (r11 = queue base)
    atomadd r10, r10, -1
    lw r1, r0, 40                   # r1 = ray->leaf_node_starting_point
    beq r15, r15, RESOLVE_START_NODE, true   # AI fix: was `lhu r1, r1, LEAF_CORE_LOOKUP_TABLE` without the <<1 (read byte 128, not entry 128)
    #ABOVE, WE ASSUME THE QUEUE HAS BEEN INSERTED WITH THE CORRECT SRAM ADDRESS TODO

no_rays_available:
    # (continues in rest of main loop file)
    
    lw r3, LOCAL_QUEUE_FLUSHING          # uint8_t flushing_queue = *(self.local_queue_flushing)
    and r14, r3, 0                       # r14 = 0
    bne r3, r14, FLUSH_PARK, false       # AI [63]: was INF_LOOP (never resumed)
NOT_FLUSHING_CORE:
    yield r8                             # yield()
    and r14, r14, 0  # AI fix: re-zero after yield (EAT_RAY_INTERRUPT may run at any yield and clobbers r4, r6-r14)
    lw r3, RAY_QUEUE_HIGH                # int queue_address_high = self.ray_queue_address_high
    setmembits r3                        # set_address_bits(queue_address_high)
    lw r3, RAY_QUEUE_LOW                 # int queue_address_low = self.ray_queue_address_low
    and r5, r15, 1                       # r5 = odd thread (bit 0 of r15)  AI fix: was r14, which is the zero register below
    mul r5, r5, 32612                    # r5 *= 32612 (offset to receiver queue for odd threads)  AI fix: was r14
    add r3, r3, r5                       # queue_address_low += r5 (select correct queue)  AI fix: was r14
    lw_d r4, r3, 8                       # int cur_ray_count = load_dram_word(queue_address_low + 8)
    blte r4, r14, DRAM_RAY_QUEUE_EMPTY, true  # if (cur_ray_count <= 0) goto DRAM_RAY_QUEUE_EMPTY
    lw_d r5, r3, 4                       # AI [238] (Alex): "full" = backlog, not count. count only holds the 256 published slots, so it
    lw_d r6, r3, 0                       #   sat at 242-255 while thousands of producers waited (Y5 2200: count 242, tail - head 26,688 rays).
    sub r5, r5, r6                       #   r5 = tail - head (bytes, 64 per ray) = rays queued + producers holding a ticket
    add r6, r14, 8192                    # AI [244] (Alex): busy when the backlog exceeds 128 rays (was 256)
    blte r5, r6, PULL_ELEM_FROM_DRAM_QUEUE, true   # at most 256 rays (nobody waiting for a slot): just pull
    getclk r5                            #   full pulls (SRAM only, no yield in between, so contexts cannot interleave)
    lw r6, PULL_T1
    lw r4, PULL_T2
    sw r4, PULL_T1
    sw r5, PULL_T2
    beq r6, r14, PULL_ELEM_FROM_DRAM_QUEUE, true   # fewer than 3 so far
    sub r6, r5, r6
    lw r4, Y1_PULL_WIN
    blte r4, r6, PULL_ELEM_FROM_DRAM_QUEUE, false  # the 3rd-last is older than the window   AI [285] (Alex): hint true -> false (taken 4.3% of 4250, Y36 6-18M)
    sw r14, PULL_T1                      # start over after asking
    sw r14, PULL_T2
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
    bgt r11, r10, RESET_PULLED_FROM_FULL_QUEUE_CNT, true
    jmp r7, CLONE_REQUEST                # uses r9-r14 and the link only; returns with r14 = 0, membits = RAY_QUEUE_HIGH
RESET_PULLED_FROM_FULL_QUEUE_CNT:
#AI[231] sw r14, PULLED_FROM_FULL_QUEUE_CNT  # *(self->pulled_from_full_queue_address) = 0
PULL_ELEM_FROM_DRAM_QUEUE:
    add r3, r3, 8                        # queue_address_low += 8 (point to count field)
    atomadd_d r4, r3, -1                 # int cur_ray_count_check = atomic_add_dram(queue_address_low + 8, -1)
    bgt r4, r14, STILL_ELEM_IN_QUEUE, false  # if (cur_ray_count_check > 0) goto STILL_ELEM_IN_QUEUE   AI [285] (Alex): hint true -> false (taken 2.3% of 15272392, Y36 6-18M)
    atomadd_d r4, r3, 1                  # atomic_add_dram(queue_address_low + 8, 1) -- undo decrement
    beq r15, r15, ray_done, true         # goto ray_done
STILL_ELEM_IN_QUEUE:
    add r3, r3, -8                       # queue_address_low -= 8 (back to base)
    atomadd_d r5, r3, 64                 # AI [178]: r5 = t = old head (ticket), advance head
    add r3, r3, 16228                      # queue_address_low += 540 (skip head/count fields, +16 base + 524 padding? -- differs from pseudocode's +16)
    and r4, r5, 0x3FFF                   # head = head & 0x00003FFF
    add r4, r3, r4                       # queue_address_low = queue_address_low + head
    add r5, r5, 1                        # AI [178]: r5 = t + 1, the published seq to wait for
WAIT_FOR_WRITE:
    lw_d r6, r4, 44                      # AI [178]: slot.seq (was the valid byte at +63)
    beq r6, r5, WFW_READY, true          # published: copy it
    jmp r10, RELAX3_R10                   # AI [179]: relax() = 3 switchctx (shared, saves SRAM: the image must end below the node table at 19968)
    beq r15, r15, WAIT_FOR_WRITE, true
WFW_READY:
    lw_d r6, r4, 0                       # load ray word [0]
    lw_d r7, r4, 4                       # load ray word [4]
    lw_d r8, r4, 8                       # load ray word [8]
    lw_d r9, r4, 12                      # load ray word [12]
    lw_d r10, r4, 16                     # load ray word [16]
    lw_d r11, r4, 20                     # load ray word [20]
    lw_d r12, r4, 24                     # load ray word [24]
    lw_d r13, r4, 28                     # load ray word [28]
    sw r6, r0, 0                         # store to ray SRAM [0]  AI fix: was sw_d (wrote to DRAM)
    sw r7, r0, 4                         # store to ray SRAM [4]  AI fix: was sw_d (wrote to DRAM)
    sw r8, r0, 8                         # store to ray SRAM [8]  AI fix: was sw_d (wrote to DRAM)
    sw r9, r0, 12                        # store to ray SRAM [12]  AI fix: was sw_d (wrote to DRAM)
    sw r10, r0, 16                       # store to ray SRAM [16]  AI fix: was sw_d (wrote to DRAM)
    sw r11, r0, 20                       # store to ray SRAM [20]  AI fix: was sw_d (wrote to DRAM)
    sw r12, r0, 24                       # store to ray SRAM [24]  AI fix: was sw_d (wrote to DRAM)
    sw r13, r0, 28                       # store to ray SRAM [28]  AI fix: was sw_d (wrote to DRAM)
    lw_d r6, r4, 32                      # load ray word [32]
    lw_d r7, r4, 36                      # load ray word [36]
    lw_d r8, r4, 40                      # load ray word [40]
    lw_d r9, r4, 44                      # load ray word [44]
    lw_d r10, r4, 48                     # load ray word [48]
    lw_d r11, r4, 52                     # load ray word [52]
    lw_d r12, r4, 56                     # load ray word [56]
    lw_d r13, r4, 60                     # load ray word [60]
    sw r6, r0, 32                        # store to ray SRAM [32]  AI fix: was sw_d (wrote to DRAM)
    sw r7, r0, 36                        # store to ray SRAM [36]  AI fix: was sw_d (wrote to DRAM)
    sw r8, r0, 40                        # store to ray SRAM [40]  AI fix: was sw_d (wrote to DRAM)
    sw r9, r0, 44                        # store to ray SRAM [44]  AI fix: was sw_d (wrote to DRAM)
    sw r10, r0, 48                       # store to ray SRAM [48]  AI fix: was sw_d (wrote to DRAM)
    sw r11, r0, 52                       # store to ray SRAM [52]  AI fix: was sw_d (wrote to DRAM)
    sw r12, r0, 56                       # store to ray SRAM [56]  AI fix: was sw_d (wrote to DRAM)
    sw r13, r0, 60                       # store to ray SRAM [60]  AI fix: was sw_d (wrote to DRAM)
    add r5, r5, 16383                    # AI [178] (Alex): free the slot for the next lap: store seq = t + 1 + 16383 = t + 16384
    sw_d r5, r4, 44                      #   (was: clear the valid byte at +63)
    add r6, r14, 1                       # r6 = 1
    sb r6, r0, 63                        # ray->active_ray = 1
    lw r1, r0, 40                        # r1 = ray->leaf_node_starting_point
    beq r15, r15, RESOLVE_START_NODE, true   # AI: shared resolver (root / table index / returning-ray stub search)
# AI: RESOLVE_START_NODE -- r1 = ray word 40 in, r1 = SRAM node to start at out, then start_ray_traversal.
#   bit 31 set -> returning ray (from a leaf, via the receiver half): it has traversed everything below our treelet root.
#                 The leaf marked our root visited and decremented depth, so resume at our root's parent (spine).
#                 Root with no parent -> ray is complete.
#   otherwise  -> LEAF_CORE_LOOKUP_TABLE[word40]; 128 = own treelet root (fresh forwarded ray).
# Clobbers r6, r7, r14.
RESOLVE_START_NODE:
    and r14, r14, 0
    bgt r14, r1, RESUME_ABOVE_TREELET, false  # 0 > r1 (signed) -> marker bit set
    sll r1, r1, 1
    lhu r1, r1, LEAF_CORE_LOOKUP_TABLE
    beq r15, r15, start_ray_traversal, true
RESUME_ABOVE_TREELET:
    lw r1, ROOT_NODE_ADDRESS                 # AI [SL]: the returning ray finished our whole treelet: leave our root upward
    beq r15, r15, SL_ASCEND, true            #   (completes the ray if the root is the global root)
DRAM_RAY_QUEUE_EMPTY:
    yield r8                             # yield()
    and r14, r14, 0  # AI fix: re-zero after yield (EAT_RAY_INTERRUPT may run at any yield and clobbers r4, r6-r14)
    beq r15, r15, CHECK_SPAWNED_RAY_POOL, true  # AI fix [46]: skip the emergency-queue check. It used RAY_QUEUE_HIGH/LOW (this core's own ray queue) instead of
                                                #   EMERGENCY_QUEUE_*, and on a count race it did count+1 (never undone) and head += 4 (emergency stride) on the RAY queue,
                                                #   so head drifted off the 64-byte grid and every later pull read a ray 12 bytes late (runs 16/19/22/23 crashes).
                                                #   Only cloning fills the emergency queue, and cloning is disabled [5][34]. Re-enable with EMERGENCY_QUEUE_* when cloning returns.

CHECK_SPAWNED_RAY_POOL:
    jmp r2, CLONE_IDLE_HOOK              # AI [53]: was IS_IDLE_BRANCH. AI [94]: called before the spawn gate (the hook only acts in context 0)
    and r2, r15, 0xF                     # AI [117] (Alex): contexts SPAWN_CTX_MIN..14 take new work when their queues are empty; lower ones
    add r3, r14, 4                       #   only drain. AI [146] (Alex): SPAWN_CTX_MIN (immediate). AI [195] (Alex): [194] reverted, back to 4 (11 spawners). AI [194] (Alex): 7 = contexts 7-14 spawn (8), 0-6 drain-only (was 4, [B3]: 11 spawners). AI [B3] (Alex): 4 = contexts 4-14 spawn (11), 0-3 stay drain-only; B2 7 (8), B1 11 (4).
#AI[382] bgt r3, r2, ray_done, true           #   15 is the interrupt context [115]. Was [114b]: mask 2 (0,1,4,5,8,9,12,13).
    bgt r3, r2, DRAIN_IDLE_SLEEP, true   # AI [382] (Alex): drain-only contexts sleep (DRAIN_IDLE_SLEEP) before going back to ray_done
    xor r2, r2, 15
    beq r2, r14, ray_done, false  # AI [285] (Alex): hint true -> false (taken 0.0% of 9608419, Y36 6-18M)
    lw r3, LOCAL_QUEUE_FLUSHING          # AI [185] (Alex): a drain is on: no new ray (back through the main loop, which parks it)
    bne r3, r14, ray_done, false  # AI [285] (Alex): hint true -> false (taken 0.0% of 9608417, Y36 6-18M)
    getclk r3                            # AI [290] (Alex): look at the emergency queue at most once per 2,000 cycles per core. Every
    lw r4, EMERG_CHK_NEXT                #   spawner context read its count (stack 0) on every pass: Y38 108.2-108.7M, this read (pc 0x0A24)
    bgt r4, r3, SPAWN_EMERG_NO, true     #   was 18.4 of stack 0's ~33 incoming far reads per cycle; 29.5K requests queued at its link,
    add r3, r3, 2000                     #   ~740 cycles per load, so a core rebooting from stack 0 needed ~1.8M cycles and Y38's last
    sw r3, EMERG_CHK_NEXT                #   claimants never joined their ownerless queues before the stall check fired.
    lw r3, EMERGENCY_QUEUE_HIGH          # AI [185] (Alex): check the emergency queue before every new ray (pooled or tile). Same claim
    setmembits r3                        #   as [164] at GET_NEW_TILE (which only ran between tiles): entries waiting and my node has
    lw r3, EMERGENCY_QUEUE_LOW           #   > 1 owner -> take the tile gate and the clone slot, return a partly spawned tile, point
    lw_d r4, r3, 8                       #   CLONE_TGT at the emergency queue, start the drain, no new ray. Context 0 claims in FLUSH_PARK.
    blte r4, r14, SPAWN_EMERG_NO, true   # no emergency entries waiting
    lw r3, RAY_QUEUE_HIGH
    setmembits r3
    lw r3, RAY_QUEUE_LOW
    lw_d r4, r3, 24                      # my node's owner_count
    add r5, r14, 1                       # N = 1: never leave a node I own alone (as [164])
    blte r4, r5, SPAWN_EMERG_NO, false  # AI [285] (Alex): hint true -> false (taken 0.4% of 977966, Y36 6-18M)
    add r4, r14, GRAB_FROM_TILE_ATOMADDER
    atomadd r4, r4, 1                    # the tile gate: no grab or return can run meanwhile (CLONE_FAIL gives it back too)
    bne r4, r14, SPAWN_EMERG_NO, false  # a context is in GET_NEW_TILE (it runs [164] itself); its holder resets the gate   AI [285] (Alex): hint true -> false (taken 4.7% of 973767, Y36 6-18M)
    add r4, r14, CLONE_BUSY
    atomadd r4, r4, 1                    # the clone slot (old value 0 wins; a holder resets it to 0)
    bne r4, r14, SPAWN_EMERG_GATE, false  # AI [285] (Alex): hint true -> false (taken 0.0% of 927641, Y36 6-18M)
    jmp r13, EMERG_CLAIM                 # AI [211] (Alex): one drainer per waiting emergency entry: claim one (r5 = 1) or give up
    bne r5, r14, SE_CLAIMED, false  # AI [285] (Alex): hint true -> false (taken 0.0% of 927505, Y36 6-18M)
    sw r14, CLONE_BUSY                   # AI [211]: no free entry: release the clone slot (and the gate below)
    beq r15, r15, SPAWN_EMERG_GATE, true
SE_CLAIMED:
    lhu r3, TILE_IS_ACTIVE               # AI [185] (Alex): return a partly spawned tile (the claim's [69] check refuses a core holding
    beq r3, r14, SE_TILE_DONE, false  # one with count <= 255, so without this every mid-tile claim would drain and fail)   AI [285] (Alex): hint true -> false (taken 0.8% of 120, Y36 6-18M)
    lw r3, TILE_DATA_COUNT
    sll r3, r3, 16
    srl r3, r3, 16                       # next ray number
    add r5, r14, 255
    bgt r3, r5, SE_TILE_DONE, false  # exhausted or already closed: nothing to return   AI [285] (Alex): hint true -> false (taken 0.0% of 119, Y36 6-18M)
    add r3, r14, TILE_DATA_COUNT
    atomadd r3, r3, 0x4000               # close it ([122]): later spawners see > 255 and go to GET_NEW_TILE
    sll r3, r3, 16
    srl r3, r3, 16                       # rays 0 .. r3-1 are spawned (exact: taken from the closing atomadd)
    bgt r3, r5, SE_TILE_DONE, false  # spawners finished it meanwhile   AI [285] (Alex): hint true -> false (taken 0.0% of 119, Y36 6-18M)
    lw r2, TILE_QUEUE_HIGH
    setmembits r2
    lw r2, TILE_QUEUE_LOW
    add r4, r2, 4
    atomadd_d r4, r4, 4                  # tail (bytes)
    add r5, r14, 0x7FFF
    add r5, r5, 0x7FFF
    add r5, r5, 1                        # 0xFFFF (an immediate 0xFFFF is sign-extended), same ring mask as the grab's head
    and r4, r4, r5
    add r4, r2, r4                       # slot = tile queue + 12 + (tail & 0xFFFF): index u16 +12, count u8 +14, valid u8 +15
SE_TILE_SLOT:
    lbu_d r5, r4, 15
    bne r5, r14, SE_TILE_SLOT, false  # previous lap's entry not taken yet (the grab clears valid)   AI [285] (Alex): hint true -> false (taken 0.0% of 119, Y36 6-18M)
    lw r5, TILE_DATA_COUNT
    srl r5, r5, 16                       # tile index (only a grab changes it, and I hold the gate)
    sh_d r5, r4, 12
    sb_d r3, r4, 14                      # rays already spawned: the next grabber continues from here
    add r5, r14, 1
    sb_d r5, r4, 15                      # valid
    add r4, r2, 8
    atomadd_d r4, r4, 1                  # tile count++
SE_TILE_DONE:
    add r4, r14, 1
    sll r4, r4, 28
    sw r4, CLONE_TGT                     # target: the emergency queue (bit 28 targets belong to context 0)
    sw r14, CLONE_TAKEN
    sw r4, LOCAL_QUEUE_FLUSHING          # stop taking work now
    sw r14, GRAB_FROM_TILE_ATOMADDER     # give the gate back (as [164])
    beq r15, r15, ray_done, true
SPAWN_EMERG_GATE:
    sw r14, GRAB_FROM_TILE_ATOMADDER     # clone slot taken: give the gate back
SPAWN_EMERG_NO:
    lw r2, RAYS_IN_FLIGHT_HIGH           # AI [231] (Alex, Y1): no new ray, pooled or tile, while more than INFLIGHT_CAP (150K) rays are in
    setmembits r2                        #   flight. In flight = rays started (tile or pool) - rays finished; rays waiting in the pool or
    lw r2, RAYS_IN_FLIGHT_LOW            #   the tile queue do not count (a hit adds nothing for the rays it spawns, see HIT_INFLIGHT_ADD)
    lw_d r3, r2, 0
    lw r4, INFLIGHT_CAP
    bgt r3, r4, SPAWN_IDLE_SLEEP, false  # AI [385] (Alex): over the in-flight cap: no work, sleep (was ray_done)
#AI[385]    bgt r3, r4, ray_done, false
    lw r2, SPAWNED_RAY_POOL_HIGH         # uint32_t spawned_ray_pool_high = self.spawned_ray_pool_high
    sw r2, r0, 44                        # AI [263]: the pool taken from (its membits), kept in the ray's unused check_left word
    setmembits r15, r2                        # set_address_bits(spawned_ray_pool_high)
    lw r2, SPAWNED_RAY_POOL_LOW          # uint32_t spawned_ray_pool_low = self.spawned_ray_pool_low
    lw_d r3, r2, 8                       # uint32_t count = load_dram_word(spawned_ray_pool_low + 8)
#AI[263]    blte r3, r14, GRAB_FROM_TILE, true   # if (count <= 0) goto grab_from_tile
    blte r3, r14, POOL_STEAL, false  # AI [263]: my pool is empty: try the other three before a tile   AI [285] (Alex): hint true -> false (taken 12.2% of 9608202, Y36 6-18M)
    add r2, r2, 8                        # spawned_ray_pool_low += 8
    atomadd_d r3, r2, -1                 # uint32_t old_cnt = atomic_add(spawned_ray_pool_low, -1)
    bgt r3, r14, CONTINUE_REMOVING_FROM_SPAWNED_RAY_POOL, true  # if (old_cnt > 0) goto CONTINUE -- differs: pseudocode checks old_cnt <= 0 to undo
    atomadd_d r3, r2, 1                  # atomic_add(spawned_ray_pool_low, 1) -- undo decrement
#AI[263]    beq r15, r15, GRAB_FROM_TILE, true   # goto grab_from_tile
POOL_STEAL:                              # AI [263] (Alex): pools (p + 1) & 3, (p + 2) & 3, (p + 3) & 3, then a tile. Same count/claim
    add r5, r14, 1                       #   as above; the pool taken is stored at r0 + 44 for the membits after the in-flight add.
PS_LOOP:
    add r6, r14, 4
    beq r5, r6, GRAB_FROM_TILE, false    # all four pools empty: tile
    lw r6, SPAWNED_RAY_POOL_HIGH
    add r6, r6, r5
    and r6, r6, 3
    sw r6, r0, 44
    setmembits r6
    add r5, r5, 1
    lw r2, SPAWNED_RAY_POOL_LOW
    lw_d r3, r2, 8                       # that pool's count
    blte r3, r14, PS_LOOP, false  # AI [285] (Alex): hint true -> false (taken 25.8% of 4020958, Y36 6-18M)
    add r2, r2, 8
    atomadd_d r3, r2, -1
    bgt r3, r14, CONTINUE_REMOVING_FROM_SPAWNED_RAY_POOL, false  # AI [285] (Alex): hint true -> false (taken 42.2% of 2984656, Y36 6-18M)
    atomadd_d r3, r2, 1                  # lost the race: undo, next pool
    beq r15, r15, PS_LOOP, true
CONTINUE_REMOVING_FROM_SPAWNED_RAY_POOL:
#AI[231] # AI [163] (Alex): pooled rays were already counted in flight by the hit that spawned them
    lw r4, RAYS_IN_FLIGHT_HIGH           # AI [231] (Alex, Y1): a pooled ray starts now: in flight +1
    setmembits r4
    lw r4, RAYS_IN_FLIGHT_LOW
    atomadd_d r15, r4, 1
    lw r4, SPAWN_CNT                     # AI [231]: rays I started this window (idle rule)
    add r4, r4, 1
    sw r4, SPAWN_CNT
#AI[263]    lw r4, SPAWNED_RAY_POOL_HIGH         # AI [B4]: back to the pool's membits
    lw r4, r0, 44                        # AI [263]: back to the membits of the pool the ray was taken from
    setmembits r4
    add r2, r2, -8                       # spawned_ray_pool_low -= 8 (back to base)
    atomadd_d r3, r2, 64                 # t = old head (bytes)
    add r11, r3, 1                       # AI [179] (Alex): pool as a per-slot sequence ring, 64-byte slots at pool + 12 + (t & mask)
                                         #   (was 32 B): the ray's 28 bytes as before (pix_xy at +24, bounce +28, light +29) and a
                                         #   32-bit seq at +32. r11 = expected seq = t + 1.
    lw r4, SPAWNED_RAY_POOL_MASK         # r4 = 0x00FFFFFF (16 MB, 262144 slots)
    and r3, r3, r4                       # head &= head_mask
    add r2, r2, r3                       # spawned_ray_pool_low += head
ENSURE_RAY_POOL_SLOT_READY:
    lw_d r3, r2, 44                      # slot.seq (pool + 12 + 32)
    beq r3, r11, RPS_READY, true         # published
    jmp r10, RELAX3_R10                  # AI [179]: relax() = 3 switchctx
    beq r15, r15, ENSURE_RAY_POOL_SLOT_READY, true
RPS_READY:
    lw_d r3, r2, 12                      # value_one = load_dram_word(spawned_ray_pool_low + 12)  -- ox
    lw_d r4, r2, 16                      # value_two = load_dram_word(spawned_ray_pool_low + 16)  -- oy
    lw_d r5, r2, 20                      # value_three = load_dram_word(spawned_ray_pool_low + 20) -- oz
    lw_d r6, r2, 24                      # value_four = load_dram_word(spawned_ray_pool_low + 24)  -- dx
    lw_d r7, r2, 28                      # value_five = load_dram_word(spawned_ray_pool_low + 28)  -- dy
    lw_d r8, r2, 32                      # value_six = load_dram_word(spawned_ray_pool_low + 32)   -- dz
    lw_d r9, r2, 36                      # pix_xy = load_dram_word(spawned_ray_pool_low + 36)
    lh_d r10, r2, 40                     # meta = load_dram_word(spawned_ray_pool_low + 40)
    lw r12, SPAWNED_RAY_POOL_MASK        # AI [179] (Alex): free the slot for the next lap: store seq = t + 1 + (16 MB - 1) = t + 16 MB
    add r11, r11, r12
    sw_d r11, r2, 44                     # (was: clear the ready byte at +43)
    sw r3, r0, 0                         # ray->ox = value_one
    sw r4, r0, 4                         # ray->oy = value_two
    sw r5, r0, 8                         # ray->oz = value_three
    sw r6, r0, 12                        # ray->dx = value_four
    sw r7, r0, 16                        # ray->dy = value_five
    sw r8, r0, 20                        # ray->dz = value_six
    sw r9, r0, 52                        # ray->pix_xy = pix_xy  -- differs: pseudocode writes to pix_x field, asm writes to offset 52
    and r3, r10, 0xFF                    # ray->bounce_count = meta & 0xFF
    srl r4, r10, 8                       # r4 = meta >> 8
    and r4, r4, 0xFF                     # ray->light_id = (meta >> 8) & 0xFF
    sb r3, r0, 60                        # store ray->bounce_count
    sb r4, r0, 61                        # store ray->light_id
    lw r5, r0, 12                        # r5 = ray->dx
    lw r6, r0, 16                        # r6 = ray->dy
    lw r7, r0, 20                        # r7 = ray->dz
    fpmul.32 r8, r5, r5                  # float len_sq = dx * dx
    fpmul.32 r9, r6, r6                  # tmp = dy * dy
    fpmul.32 r10, r7, r7                 # tmp2 = dz * dz
    fpadd r8, r8, r9                      # len_sq += tmp
    fpadd r8, r8, r10                     # len_sq += tmp2
    jmp r9, INV_SQRT                     # float inv_len = fast_inv_sqrt(len_sq)  -- result in r8
    fpmul.32 r5, r5, r8                   # ray->dx = dx * inv_len
    fpmul.32 r6, r6, r8                   # ray->dy = dy * inv_len
    fpmul.32 r7, r7, r8                   # ray->dz = dz * inv_len
    sw r5, r0, 12                        # AI [214] (Alex): store the normalized direction. It was only used for inv_dir, so words
    sw r6, r0, 16                        #   12-20 kept L - Poff (length = light distance) and triangle t came out in units of it:
    sw r7, r0, 20                        #   hits up to dist^2 past the light were accepted (floor leaf 32 behind the lights).
    add r9, r5, 0                        # r9 = ray->dx (move for RECIPROCAL call)
    jmp r10, RECIPROCAL                  # ray->inv_dx = reciprocal(ray->dx)  -- result in r9
    sw r9, r0, 24                        # store ray->inv_dx
    add r9, r6, 0                        # r9 = ray->dy
    jmp r10, RECIPROCAL                  # ray->inv_dy = reciprocal(ray->dy)
    sw r9, r0, 28                        # store ray->inv_dy
    add r9, r7, 0                        # r9 = ray->dz
    jmp r10, RECIPROCAL                  # ray->inv_dz = reciprocal(ray->dz)
    sw r9, r0, 32                        # store ray->inv_dz
    and r14, r14, 0                      # r14 = 0
    beq r4, r14, IS_NOT_SHADOW, false    # if (light_id == 0) goto IS_NOT_SHADOW  AI fix: was `blte r14, r4` (0 <= light_id: always true, so shadow rays got t_max = INF)
    add r9, r8, 0                        # r9 = inv_len (for shadow ray t_max = 1/|d| = distance to light)
    jmp r10, RECIPROCAL                  # ray->t_max = reciprocal(inv_len)
    sw r9, r0, 36                        # AI fix: store ray->t_max (result was computed but never stored)
    beq r15, r15, FINISH_SETTING_OTHER_RAY_FIELDS, true  # goto FINISH_SETTING_OTHER_RAY_FIELDS
IS_NOT_SHADOW:
    lw r2, INFINITY                      # r2 = 0x7F800000
    sw r2, r0, 36                        # ray->t_max = INFINITY
FINISH_SETTING_OTHER_RAY_FIELDS:
    and r14, r14, 0                      # r14 = 0
    sw r14, r0, 44                       # ray->check_left = 0
    sw r14, r0, 48                       # ray->check_right = 0
    add r13, r14, -1                     # r13 = 0xFFFFFFFF
    sw r13, r0, 56                       # ray->tri_index = 0xFFFFFFFF
    add r12, r14, 1                      # r12 = 1
    sb r12, r0, 63                       # ray->active_ray = 1
    sb r14, r0, 62                       # ray->ray_depth = 0  -- differs: pseudocode doesn't explicitly set ray_depth here
    add r1, r14, 20480                   # AI [292]: node base 0x5000 (was 20224). AI fix [94]: start pooled rays at the global root (node 0's slot), like primaries. Was
                                         #   ROOT_NODE_ADDRESS = this core's treelet root, so shadow rays taken by a non-root core started
                                         #   mid-tree with depth 0 and only saw part of the scene.
    beq r15, r15, start_ray_traversal, true  # goto start_ray_traversal
GRAB_FROM_TILE:
    lh r2, TILE_IS_ACTIVE                # uint16_t is_active = *(self.tile_data_sram->is_active)
    and r14, r14, 0                      # r14 = 0
    beq r2, r14, GET_NEW_TILE, false     # if (!is_active) goto get_new_tile
    lw r2, TILE_DATA_COUNT               # uint32_t tile_total_count = *(self.tile_data_sram->count)
    sll r2, r2, 16                       # AI [122]: count is the low 16 bits (the tile index sits in the high 16)
    srl r2, r2, 16
    add r3, r14, 255                     # r3 = 255
    bgt r2, r3, GET_NEW_TILE, false  # AI fix [120]: exhausted tile -> GET_NEW_TILE (gate + getowner). Was SKIP_RETURNING_TILE, which   AI [285] (Alex): hint true -> false (taken 0.0% of 638678, Y36 6-18M)
                                         #   is inside GET_NEW_TILE's getowner region: it reached `relinquish` without owning the core
                                         #   (run 89 panic, core 3035 cycle 3.46M: ctx 6 relinquished while ctx 4 held ownership).
    lw r2, RAYS_SPAWNED_FROM_TILE        # uint32_t rays_spawned_from_tile = *(self.tile_data_sram->rays_spawned_from_tile)
    add r3, r14, 7                       # r3 = 7  # TODO, Threshold for when to return tile to queue
    bgt r3, r2, SPAWN_FROM_TILE, true  # if (rays_spawned_from_tile < 7) goto spawn_from_tile   AI [285] (Alex): hint false -> true (taken 84.0% of 638401, Y36 6-18M)
    lw r4, RAYS_FORWARDED_OUT_FROM_TILE  # uint32_t rays_forwarded_out_from_tile = *(self.tile_data_sram->rays_forwarded_out_from_tile)
    sll r4, r4, 1                        # rays_forwarded_out_from_tile <<= 1
    bgt r2, r4, SPAWN_FROM_TILE, true    # if (rays_forwarded_out_from_tile < rays_spawned_from_tile) goto spawn_from_tile
GET_NEW_TILE:
    add r2, r14, GRAB_FROM_TILE_ATOMADDER
    atomadd r2, r2, 1
    bne r2, r14, ray_done, false
                                         # AI [164] (Alex): between tiles, a spawner of a node with more than 1 owner claims a waiting
                                         #   emergency-queue node instead of a new tile (idle cores alone never got to them: no core
                                         #   is idle once the chip is busy). From here the core takes no new work: LOCAL_QUEUE_FLUSHING
                                         #   rejects incoming rays and parks contexts before they pull from the DRAM queue. Context 0
                                         #   runs the [162] claim (drain, writer lock, rule 4, pop only then, reboot); any failure clears
                                         #   the flag and the slot and the core resumes. Nothing is popped before the switch is certain.
    lw r3, EMERGENCY_QUEUE_HIGH
    setmembits r3
    lw r3, EMERGENCY_QUEUE_LOW
    lw_d r4, r3, 8                       # emergency entries waiting
    blte r4, r14, GNT_TAKE_TILE, true
    lw r3, RAY_QUEUE_HIGH
    setmembits r3
    lw r3, RAY_QUEUE_LOW
    lw_d r4, r3, 24                      # my node's owner_count
    add r5, r14, 1                       # N = 1: never leave a node I own alone (branch nodes keep >= 1 owner)
    blte r4, r5, GNT_TAKE_TILE, false  # AI [285] (Alex): hint true -> false (taken 0.0% of 92, Y36 6-18M)
    add r4, r14, CLONE_BUSY
    atomadd r4, r4, 1                    # the clone slot (old value 0 wins; a holder resets it to 0)
    bne r4, r14, GNT_TAKE_TILE, false  # AI [285] (Alex): hint true -> false (taken 0.0% of 92, Y36 6-18M)
    jmp r13, EMERG_CLAIM                 # AI [211] (Alex): one drainer per waiting emergency entry
    bne r5, r14, GNT_CLAIMED, false  # AI [285] (Alex): hint true -> false (taken 0.0% of 92, Y36 6-18M)
    sw r14, CLONE_BUSY                   # AI [211]: no free entry: release the clone slot, take a tile
    beq r15, r15, GNT_TAKE_TILE, true
GNT_CLAIMED:
    add r4, r14, 1
    sll r4, r4, 28
    sw r4, CLONE_TGT                     # target: the emergency queue (bit 28 targets belong to context 0; context 15 leaves them)
    sw r14, CLONE_TAKEN
    sw r4, LOCAL_QUEUE_FLUSHING          # stop taking work now (context 0 picks the target up in FLUSH_PARK)
    sw r14, GRAB_FROM_TILE_ATOMADDER     # no new tile: give the gate back
    beq r15, r15, ray_done, true
GNT_TAKE_TILE:
                                         # AI [122] (Alex): no getowner here any more. It waited for every other context to yield,
                                         #   but contexts in SEND_RAY_LOOP / ENSURE_SPACE never yield, so the core froze with all
                                         #   yielding contexts parked, context 15 included (run 90: ~75 branch cores at 5M). The gate
                                         #   above serializes grabbers; spawners read the tile index from the same word as their ray
                                         #   number (TILE_DATA_COUNT = tile << 16 | count), so a grab cannot mix two tiles' data.
    lw r2, TILE_QUEUE_HIGH               # uint32_t tile_pool_high = self.tile_pool_high
    setmembits r2                        # set_address_bits(tile_pool_high)
    lw r2, TILE_QUEUE_LOW                # uint32_t tile_pool_low = self.tile_pool_low
    lhu r3, TILE_IS_ACTIVE               # AI [186c] (Alex): tile return rewritten (old code below, commented). The old one: `and r3, r3,
    beq r3, r14, SKIP_RETURNING_TILE, true  # 0xFFFF` is a no-op (sign-extended), so the tail was never masked; it skipped ahead past a   AI [285] (Alex): hint false -> true (taken 62.0% of 1294, Y36 6-18M)
    lw r3, TILE_DATA_COUNT               #   valid slot into slots other returners had reserved; and it decided by RAYS_SPAWNED_FROM_TILE,
    sll r3, r3, 16                       #   which is <= 255 for a finished resumed tile, and is never reset when no new tile is found, so
    srl r3, r3, 16                       #   the same tile could be returned again with a wrapped count (pixels redone).
    add r5, r14, 255                     # Now as [185]: decide by the tile's own count, close it with the [122] atomadd (exact count),
    bgt r3, r5, SKIP_RETURNING_TILE, false  # reserve a masked tail slot, wait on that slot, publish, count++.   AI [285] (Alex): hint true -> false (taken 22.2% of 492, Y36 6-18M)
    add r3, r14, TILE_DATA_COUNT
    atomadd r3, r3, 0x4000               # close it ([122]): late spawners see > 255 and go to GET_NEW_TILE
    sll r3, r3, 16
    srl r3, r3, 16                       # rays 0 .. r3-1 are spawned
    bgt r3, r5, SKIP_RETURNING_TILE, false  # finished meanwhile   AI [285] (Alex): hint true -> false (taken 0.0% of 383, Y36 6-18M)
    add r4, r2, 4
    atomadd_d r4, r4, 4                  # tail (bytes)
    add r5, r14, 0x7FFF
    add r5, r5, 0x7FFF
    add r5, r5, 1                        # 0xFFFF
    and r4, r4, r5
    add r4, r2, r4                       # slot = tile queue + 12 + (tail & 0xFFFF)
GNT_RET_SLOT:
    lbu_d r5, r4, 15
    bne r5, r14, GNT_RET_SLOT, false  # previous lap's entry not taken yet   AI [285] (Alex): hint true -> false (taken 0.0% of 383, Y36 6-18M)
    lw r5, TILE_DATA_COUNT
    srl r5, r5, 16                       # tile index
    sh_d r5, r4, 12
    sb_d r3, r4, 14                      # rays already spawned
    add r5, r14, 1
    sb_d r5, r4, 15                      # valid
    add r4, r2, 8
    atomadd_d r4, r4, 1                  # tile count++
#AI[186c]     lhu r3, TILE_IS_ACTIVE               # uint8_t tile_rays_spawned = *(self.tile_data_sram->is_active)  -- differs: pseudocode checks count not is_active
#AI[186c]     beq r3, r14, SKIP_RETURNING_TILE, false  # if (tile_rays_spawned != 0) goto skip_returning_tile  -- differs: pseudocode checks count > 255
#AI[186c]     lw r3, RAYS_SPAWNED_FROM_TILE        # r3 = rays_spawned_from_tile
#AI[186c]     add r4, r14, 255                     # r4 = 255
#AI[186c]     bgt r3, r4, SKIP_RETURNING_TILE, true  # if (rays_spawned_from_tile > 255) goto skip_returning_tile
#AI[186c]     # SAI PLEASE WRITE HERE - BETSKI
#AI[186c]     # tile_pool_low += 4;
#AI[186c]     add r2, r2, 4
#AI[186c]     # uint32_t bytes_relative_tail = atomic_add_dram(tile_pool_low, 4);
#AI[186c]     atomadd_d r3, r2, 4     # r3 = bytes_relative_tail
#AI[186c]     # tile_pool_low += 4;
#AI[186c]     add r2, r2, 4
#AI[186c]     # atomic_add_dram(tile_pool_low, 1);
#AI[186c]     atomadd_d r4, r2, 1
#AI[186c]     # bytes_relative_tail &= 0x0000FFFF;
#AI[186c]     and r3, r3, 0xFFFF
#AI[186c]     # tile_pool_low += bytes_relative_tail;
#AI[186c]     add r2, r2, r3
#AI[186c] loop_on_putting_tile_back:
#AI[186c]     # tile_pool_low += 4;
#AI[186c]     add r2, r2, 4
#AI[186c]     # uint8_t is_valid = load_dram_byte(tile_pool_low + 3);
#AI[186c]     lbu_d r3, r2, 3
#AI[186c]     # if (is_valid != 0)
#AI[186c]     # {
#AI[186c]     #     goto loop_on_putting_tile_back;
#AI[186c]     # }
#AI[186c]     and r14, r14, 0
#AI[186c]     bne r3, r14, loop_on_putting_tile_back, false
#AI[186c]     # tile_y_index = self.tile_data_sram->tile_y_index  (offset 7 from struct base)
#AI[186c]     lw r3, TILE_INTER_INDEX_Y          # r3 = tile_y_index
#AI[186c]     # tile_y_index *= 160
#AI[186c]     and r4, r4, 0
#AI[186c]     add r4, r4, 160
#AI[186c]     mul r3, r3, r4                       # r3 = tile_y_index * 160
#AI[186c]     # tile_x_index = self.tile_data_sram->tile_x_index  (offset 6 from struct base)
#AI[186c]     lw r4, TILE_INTER_INDEX_X          # r4 = tile_x_index
#AI[186c]     # uint16_t tile_index = tile_y_index * 160 + tile_x_index
#AI[186c]     add r3, r3, r4                       # r3 = tile_index
#AI[186c]     # store_dram_half(tile_pool_low, tile_index)
#AI[186c]     # r2 currently points at the slot base (is_valid byte is at +3)
#AI[186c]     sh_d r3, r2, 0                       # store tile_index as half at slot base
#AI[186c]     # uint8_t tile_rays_spawned = *(self.tile_data_sram->count)
#AI[186c]     add r3, r14, TILE_DATA_COUNT         # r3 = tile_rays_spawned (count). AI [122]: close the old tile and read its count in one
#AI[186c]     atomadd r3, r3, 0x4000               #   atomic step (was lbu). Without getowner other contexts may still be spawning from it;
#AI[186c]     and r3, r3, 0xFF                     #   the +0x4000 sends them to GET_NEW_TILE, so the count returned to the pool is exact.
#AI[186c]     # tile_pool_low += 2
#AI[186c]     add r2, r2, 2                        # r2 = slot base + 2
#AI[186c]     # store_dram_byte(tile_pool_low, tile_rays_spawned)
#AI[186c]     sb_d r3, r2, 0                       # store count byte at slot+2
#AI[186c]     # tile_pool_low += 1
#AI[186c]     add r2, r2, 1                        # r2 = slot base + 3
#AI[186c]     # uint8_t one_small = 1
#AI[186c]     # store_dram_byte(tile_pool_low, one_small)
#AI[186c]     and r3, r3, 0
#AI[186c]     add r3, r3, 1                        # r3 = 1
#AI[186c]     sb_d r3, r2, 0                       # store is_valid = 1 at slot+3

SKIP_RETURNING_TILE: 
    
    ; add r2, r2, 8                        # tile_pool_low += 8 (point to count field)
    ; atomadd_d r15, r2, 1                 # atomic_add_dram(tile_pool_low, 1) -- increment tile count
    ; add r2, r2, -4                        # tile_pool_low -= 4 (point to tail field)
    ; atomadd_d r3, r2, 4                  # uint32_t bytes_relative_tail = atomic_add_dram(tile_pool_low, 4)
    ; add r4, r14, 255                     # r4 = 255
    ; sll r4, r4, 8                        # r4 = 255 << 8 = 0xFF00
    ; add r4, r4, 255                      # r4 = 0xFFFF
    ; and r3, r3, r4                       # bytes_relative_tail &= 0x0000FFFF
    ; add r2, r2, r3                       # tile_pool_low += bytes_relative_tail
    ; add r2, r2, 8                        # tile_pool_low += 8 (skip header)

    # uint32_t tile_pool_low = self.tile_pool_low;
    lw r2, TILE_QUEUE_LOW
    # uint32_t count = load_dram_word(tile_pool_low + 8);
    add r2, r2, 8
    lw_d r3, r2, 0
    add r2, r2, -8
    and r14, r14, 0
    # if (count <= 0) { goto skip_grabbing_tile_rays; }
    blte r3, r14, TILE_EMPTY_SWEEP, false  # AI [162]: tile queue empty: sweep the node table (was SKIP_GRABBING_TILE_RAYS)   AI [285] (Alex): hint true -> false (taken 0.0% of 1294, Y36 6-18M)
    # tile_pool_low += 8;
    add r2, r2, 8
    # uint32_t old_cnt = atomic_add(tile_pool_low, -1);
    atomadd_d r3, r2, -1
    # if (old_cnt <= 0) { atomic_add(tile_pool_low, 1); goto skip_grabbing_tile_rays; }
    bgt r3, r14, DONT_SKIP_GRABBING_TILE, true  # AI [285] (Alex): hint false -> true (taken 100.0% of 1294, Y36 6-18M)
    atomadd_d r3, r2, 1
    beq r15, r15, SKIP_GRABBING_TILE_RAYS, true
DONT_SKIP_GRABBING_TILE:
    # tile_pool_low -= 8;
    add r2, r2, -8
    # uint32_t head = atomic_add(tile_pool_low, 4);
    atomadd_d r3, r2, 4
    # uint32_t head_mask = 0x0000FFFF;
    add r4, r14, 0x7FFF
    add r4, r4, 0x7FFF
    add r4, r4, 1
    # head &= head_mask;
    and r3, r3, r4
    # tile_pool_low += head;
    add r2, r2, r3

WAIT_FOR_TILE_SLOT_TO_OPEN:
    # slot_ready = load_dram_byte(tile_pool_low + 15)
    lbu_d r3, r2, 15                     
    # if (slot_ready == 0)
    # {
    #     goto ensure_tile_slot_ready;
    # }
    beq r3, r14, WAIT_FOR_TILE_SLOT_TO_OPEN, false

    # uint16_t tile_index = load_dram_half(tile_pool_low + 12);
    # uint16_t tile_cnt = load_dram_byte(tile_pool_low + 14);
    # tile_pool_low += 15;
    # store_dram_byte(tile_pool_low, 0);
    lhu_d r3, r2, 12                     # r3 = tile_index  (uint16 at +12)
    lbu_d r4, r2, 14                     # r4 = tile_cnt    (uint8  at +14)
    sb_d r14, r2, 15                     # is_valid = 0

    # self.tile_data_sram->count = tile_cnt;
    sll r7, r3, 16                       # AI [122]: packed TILE_DATA_COUNT = tile << 16 | count, stored after X/Y below
    or r7, r7, r4

    # uint32_t tile_y_index = tile_index / 160;
    # uint32_t tile_x_index = tile_y_index * 160;
    # tile_x_index = tile_index - tile_x_index;
    and r5, r5, 0
    add r5, r5, 160
    div r5, r3, r5                       # r5 = tile_y_index = tile_index / 160
    mul r6, r5, 160                      # r6 = tile_y_index * 160  (temp for subtraction)
    sub r6, r3, r6                       # r6 = tile_x_index = tile_index - tile_y_index*160

    # self.tile_data_sram->tile_x_index = tile_x_index;
    # self.tile_data_sram->tile_y_index = tile_y_index;

    # uint32_t zero = 0;
    # *(self.tile_data_sram->cur_ray_spawned_from_tile + 0) = zero;
    # *(self.tile_data_sram->cur_ray_spawned_from_tile + 4) = zero;
    # *(self.tile_data_sram->cur_ray_spawned_from_tile + 8) = zero;
    # *(self.tile_data_sram->cur_ray_spawned_from_tile + 12) = zero;
    add r2, r14, TILE_DATA_COUNT
    sw r14, r2, 16
    sw r14, r2, 20
    sw r14, r2, 24
    sw r14, r2, 28
    sw r14, r2, 36
# TILE_DATA_COUNT: 
# .data 0 #count
# TILE_IS_ACTIVE: 
# .data 0 
# TILE_INTER_INDEX_X: 
# .data 0 
# TILE_INTER_INDEX_Y:
# .data 0
# TILE_CUR_RAY_SPAWNED:
# .data 0 #cur_ray_spawned_from_tile[16] in bytes
# .data 0 
# .data 0 
# .data 0
# RAYS_SPAWNED_FROM_TILE: 
# .data 0 #rays_spawned_from_tile
# RAYS_FORWARDED_OUT_FROM_TILE: 
# .data 0 #rays_forwarded_out_from_tile
    # *(self.tile_data_sram->cur_ray_spawned_from_tile + self.thread_id) = 1;
    and r3, r15, 0xF                     # r3 = thread_id
    add r3, r2, r3
    add r4, r14, 1
    sb r4, r3, 16
    sw r4, r2, 32                         # rays_spawned_from_tile = 1 (+32; AI [339]: the comment said cur_ray_spawned_from_tile[thread_id])
    sw r7, TILE_DATA_COUNT               # AI [122]: publish the new tile (index + count in one store); no getowner to release
    sw r4, TILE_IS_ACTIVE

    and r14, r14, 0                      # AI fix [69]: release the tile-grab gate. It was never reset, so each core could fetch one tile ever.
    sw r14, GRAB_FROM_TILE_ATOMADDER

    # Bro tf were you cooking below this????
SPAWN_FROM_TILE:
    lw r2, RAYS_IN_FLIGHT_HIGH           # AI [74]: admission control. Unbounded tile spawning filled the queue cycle node 4 <-> node 5 (and
    setmembits r2                        #   root) until every context of those cores blocked in ENSURE_SPACE_IN_QUEUE: deadlock (run 42).
    lw r2, RAYS_IN_FLIGHT_LOW            #   AI [163] (Alex): one counter of rays in flight (stack 2, was RAYS_ENTERED - RAYS_COMPLETED)
    lw_d r3, r2, 0                       #   r3 = rays in flight
    lw r4, INFLIGHT_CAP
    bgt r3, r4, SPAWN_IDLE_SLEEP, false  # AI [385] (Alex): over the in-flight cap: no work, sleep (was ray_done)
#AI[385]    bgt r3, r4, ray_done, false          # too many rays in flight: do not start a new primary ray now
                                         # AI [198] (Alex): branch growth is done by NL_TICK (spawn growth below NL_INFL_LOW)
BR_GROW_DONE:
    and r14, r14, 0                      # r14 = 0
    add r2, r14, TILE_DATA_COUNT         # uint16_t tile_data_sram_address = &(self.tile_data_sram->count)
    atomadd r3, r2, 1                    # uint32_t ray_num_from_tile = atomic_add(tile_data_sram_address, 1)
    srl r9, r3, 16                       # AI [122]: r9 = tile index, from the same word as the ray number
    sll r3, r3, 16
    srl r3, r3, 16                       # r3 = ray number
    add r4, r14, 255                     # r4 = 255
    bgt r3, r4, GET_NEW_TILE, false      # if (ray_num_from_tile > 255) goto get_new_tile
    lw r6, RAYS_IN_FLIGHT_HIGH           # AI [B4]: stack 2 (membits may be stack 0 or RAY_QUEUE_HIGH here)
    setmembits r6
    lw r5, RAYS_IN_FLIGHT_LOW            # AI fix [76]: count the ray only once it is really spawned (was before the tile-exhausted
    atomadd_d r15, r5, 1                 #   check, so every visit to an exhausted tile leaked one count; run 44 hit the cap with ~0 real rays)
    lw r5, SPAWN_CNT                     # AI [231] (Alex, Y1): rays I started this window (idle rule)
    add r5, r5, 1
    sw r5, SPAWN_CNT
                                         # AI [163] (Alex): rays in flight +1 for the primary. Spawned rays are counted by the hit that
                                         #   spawns them (COMPLETE_RAY); every finished ray subtracts 1.
    add r2, r2, 32                       # tile_data_sram_address += 32 (point to rays_spawned counter; AI [339]: comment said 28)
    atomadd r15, r2, 1                   # atomic_add(tile_data_sram_address, 1) -- increment rays spawned
    add r2, r2, -32                       # tile_data_sram_address -= 32
    and r4, r3, 0xF                      # uint32_t intra_tile_x = ray_num_from_tile & 0xF
    srl r5, r3, 4                        # uint32_t intra_tile_y = ray_num_from_tile >> 4
    add r6, r14, 160                     # AI [122]: tile x/y from the index in r9 (was loaded from TILE_INTER_INDEX_X/Y, which a
    div r7, r9, r6                       #   concurrent grab could already have rewritten)
    mul r6, r7, 160
    sub r6, r9, r6                       # r6 = inter_tile_x, r7 = inter_tile_y
    sll r6, r6, 4                        # inter_tile_x <<= 4
    sll r7, r7, 4                        # inter_tile_y <<= 4
    add r6, r6, r4                       # uint32_t pix_x = inter_tile_x + intra_tile_x
    add r7, r7, r5                       # uint32_t pix_y = inter_tile_y + intra_tile_y
    sh r6, r0, 52                        # ray->pix_x = pix_x
    sh r7, r0, 54                        # ray->pix_y = pix_y
    lw r2, INT_TO_FLOAT_TABLE_HIGH       # uint32_t itof_table_high = self.itof_table_high
    setmembits r2                        # set_address_bits(itof_table_high)
    lw r2, INT_TO_FLOAT_TABLE_LOW        # uint32_t itof_table_low = self.itof_table_low
    sll r6, r6, 2                        # uint32_t x_offset = pix_x << 2
    sll r7, r7, 2                        # uint32_t y_offset = pix_y << 2
    add r6, r2, r6                       # r6 = itof_table_low + x_offset
    add r7, r2, r7                       # r7 = itof_table_low + y_offset
    lw_d r3, r6, 0                       # float fpix_x = load_dram_word(itof_table_low + x_offset)
    lw_d r4, r7, 0                       # float fpix_y = load_dram_word(itof_table_low + y_offset)
    lw r5, CAM_X                         # float cam_cx = *(self.cam_x)  -- differs: pseudocode uses cam_cx here, asm uses CAM_X
    sw r5, r0, 0                         # ray->ox = cam_x  -- storing camera origin
    lw r6, CAM_Y                         # float cam_cy = *(self.cam_y)
    sw r6, r0, 4                         # ray->oy = cam_y
    lw r6, CAM_Z                         # float cam_cy = *(self.cam_y)
    sw r6, r0, 8                         # ray->oy = cam_y

# --- Camera-space direction ---
    lw r5, CAM_CX
    lw r6, CAM_CY
    lw r7, CAM_INV_FOCAL
    fpsub.32 r8, r3, r5                  # r8 = dx_cam = fpix_x - CAM_CX
    fpsub.32 r9, r6, r4                  # r9 = dy_cam = fpix_y - CAM_CY
    fpmul.32 r2, r8, r7                  # r2 = dx_cam *= inv_focal
    fpmul.32 r3, r9, r7                  # r3 = dy_cam *= inv_focal
    lw r4, NEG_ONE                       # r4 = dz_cam = -1.0
    # Now: r2 = dx_cam, r3 = dy_cam, r4 = dz_cam (in camera space)

    # --- Basis transform: world_dir = dx_cam*right + dy_cam*up - dz_cam*forward ---
    # (negation on forward: dz_cam = -1 means "along forward", so -dz_cam*forward = +forward)

    # X component
    lw r5, CAM_RIGHT_X
    lw r6, CAM_UP_X
    lw r7, CAM_DX
    fpmul.32 r5, r2, r5                  # dx_cam * right.x
    fpmul.32 r6, r3, r6                  # dy_cam * up.x
    fpmul.32 r7, r4, r7                  # dz_cam * forward.x
    fpadd.32 r5, r5, r6
    fpsub.32 r8, r5, r7                  # r8 = dx_world

    # Y component
    lw r5, CAM_RIGHT_Y
    lw r6, CAM_UP_Y
    lw r7, CAM_DY
    fpmul.32 r5, r2, r5
    fpmul.32 r6, r3, r6
    fpmul.32 r7, r4, r7
    fpadd.32 r5, r5, r6
    fpsub.32 r9, r5, r7                  # r9 = dy_world

    # Z component
    lw r5, CAM_RIGHT_Z
    lw r6, CAM_UP_Z
    lw r7, CAM_DZ
    fpmul.32 r5, r2, r5
    fpmul.32 r6, r3, r6
    fpmul.32 r7, r4, r7
    fpadd.32 r5, r5, r6
    fpsub.32 r10, r5, r7                 # r10 = dz_world

    # Move world dirs into r2, r3, r4 (they need to survive INV_SQRT + 3x RECIPROCAL).
    add r2, r8, 0                        # r2 = dx_world
    add r3, r9, 0                        # r3 = dy_world
    add r4, r10, 0                       # r4 = dz_world

    # --- Length squared ---
    fpmul.32 r5, r2, r2                  # dx²
    fpmul.32 r6, r3, r3                  # dy²
    fpmul.32 r7, r4, r4                  # dz²
    fpadd.32 r5, r5, r6
    fpadd.32 r8, r5, r7                  # r8 = len_sq (INV_SQRT input)

    # --- Inverse length ---
    jmp r9, INV_SQRT                     # r8 in/out (= inv_len on return), r9 link, r10+ clobbered
    # r2, r3, r4 (world dirs) preserved; r8 now holds inv_len


    fpmul.32 r9, r8, r2                   # inv_dx intermediate: inv_len * dx
    sw r9, r0, 12
    jmp r10, RECIPROCAL                  # ray->inv_dx = reciprocal(inv_len * dx)  -- differs: pseudocode does reciprocal(dx) separately
    sw r9, r0, 24                        # store ray->inv_dx
    fpmul.32 r9, r8, r3                   # inv_dy intermediate
    sw r9, r0, 16
    jmp r10, RECIPROCAL                  # ray->inv_dy = reciprocal(inv_len * dy)
    sw r9, r0, 28                        # store ray->inv_dy
    fpmul.32 r9, r8, r4                   # inv_dz intermediate
    sw r9, r0, 20
    jmp r10, RECIPROCAL                  # ray->inv_dz = reciprocal(inv_len * dz)
    sw r9, r0, 32                        # store ray->inv_dz
    lw r2, INFINITY                      # r2 = 0x7F800000
    sw r2, r0, 36                        # ray->t_max = INFINITY
    and r14, r14, 0                      # r14 = 0
    sw r14, r0, 44                       # ray->check_left = 0
    sw r14, r0, 48                       # ray->check_right = 0
    sw r14, r0, 60                       # ray->bounce_count = 0
    add r13, r14, 1                      # r13 = 1
    add r12, r14, -1                     # r12 = 0xFFFFFFFF
    sw r12, r0, 56                       # ray->tri_index = 0xFFFFFFFF
    sb r13, r0, 63                       # ray->active_ray = 1
    add r1, r14, 20480             # AI [292]: node base 0x5000 (was 20224). node = self.sram_node_base_address  AI [53]/[61]: node base moved (was 16128)
    beq r15, r15, start_ray_traversal, true   # goto start_ray_traversal
TILE_EMPTY_SWEEP:                        # AI [162] (Alex): tile queue empty (it can refill: tiles are returned). Sweep a batch of the node
    and r14, r14, 0                      #   table for an ownerless node with rays that is not on the emergency queue, and clone onto it.
    sw r14, GRAB_FROM_TILE_ATOMADDER     # give the tile gate back first
    getclk r3
    lw r4, SWEEP_NEXT
#AI[289]    bgt r4, r3, SKIP_GRABBING_TILE_RAYS, true
    bgt r4, r3, SKIP_GRAB_GATE_FREE, true   # AI [289]: gate already given back above
    lw r4, SWEEP_WINDOW
    add r4, r3, r4
    sw r4, SWEEP_NEXT
    lw r4, CLONE_BUSY
#AI[289]    bne r4, r14, SKIP_GRABBING_TILE_RAYS, true   # the clone slot is taken
    bne r4, r14, SKIP_GRAB_GATE_FREE, true   # the clone slot is taken
    lw r4, RAY_QUEUE_HIGH
    setmembits r4
    lw r4, RAY_QUEUE_LOW
    lw_d r5, r4, 24                      # my node's owners: a branch keeps >= 1, so its last owner never sweeps
    add r6, r14, 1
#AI[289]    blte r5, r6, SKIP_GRABBING_TILE_RAYS, true
    blte r5, r6, SKIP_GRAB_GATE_FREE, true   # AI [289]: gate already given back above
    lw r2, EMERGENCY_QUEUE_HIGH
    setmembits r2                        # stack 0: cursor, node table, flags
    lw r4, SWEEP_CURSOR_LOW
    add r5, r14, 16
    atomadd_d r5, r4, r5                 # first node of my batch of 16
    lw_d r6, r4, 4                       # node count (main.rs)
#AI[289]    blte r6, r14, SKIP_GRABBING_TILE_RAYS, true
    blte r6, r14, SKIP_GRAB_GATE_FREE, true   # AI [289]: gate already given back above
    add r7, r14, 16
SW_LOOP:
    mod r8, r5, r6                       # node i
    lw r9, NODE_ID_TABLE_LOW
    sll r10, r8, 3
    add r9, r9, r10
    lw_d r11, r9, 0                      # its queue (high, low)
    lw_d r12, r9, 4
    setmembits r11
    lw_d r13, r12, 24                    # owners
    bne r13, r14, SW_NEXT, true
    lw_d r13, r12, 8                     # rays waiting
    blte r13, r14, SW_NEXT, true
    setmembits r2
    lw r9, EMERG_FLAG_LOW
    sll r10, r8, 2
    add r9, r9, r10
    atomadd_d r13, r9, 1                 # its flag: take it only if it is not on the emergency queue
    bne r13, r14, SW_NEXT, true
    add r12, r8, 0                       # q
    add r9, r14, CLONE_BUSY
    atomadd r9, r9, 1
    bne r9, r14, SW_PUSH, true           # slot taken meanwhile: queue it instead (the flag stays set)
    add r9, r14, 1
    sll r9, r9, 29
    or r9, r9, r8
    sw r9, CLONE_TGT                     # context 0 claims it (context 15 queues it if context 0 has not within IDLE_WINDOW)
    getclk r9
    sw r9, CLONE_TGT_TIME
    sw r14, CLONE_TAKEN
#AI[289]    beq r15, r15, SKIP_GRABBING_TILE_RAYS, true
    beq r15, r15, SKIP_GRAB_GATE_FREE, true   # AI [289]: gate already given back above
SW_PUSH:
    jmp r13, EMERG_PUSH
#AI[289]    beq r15, r15, SKIP_GRABBING_TILE_RAYS, true
    beq r15, r15, SKIP_GRAB_GATE_FREE, true   # AI [289]: gate already given back above
SW_NEXT:
    setmembits r2
    add r5, r5, 1
    add r7, r7, -1
    bne r7, r14, SW_LOOP, true
#AI[289]    beq r15, r15, SKIP_GRABBING_TILE_RAYS, true
    beq r15, r15, SKIP_GRAB_GATE_FREE, true   # AI [289]: gate already given back above
SKIP_GRABBING_TILE_RAYS:                 # AI [122]: only the gate to give back now (was also setctx 16 / relinquish, [69])
    and r14, r14, 0
    sw r14, GRAB_FROM_TILE_ATOMADDER
SKIP_GRAB_GATE_FREE:                     # AI [289] (Alex): TILE_EMPTY_SWEEP gives the gate back on entry, and its exits came here and
                                         #   stored 0 again, wiping the hold of a context that had taken the gate in between. A third
                                         #   context could then enter GNT_TAKE_TILE with the second still inside, and its publish
                                         #   overwrote the other's freshly taken tile without returning it (Y38t: core 115 ctx 4 took
                                         #   tile 13915 at ray 252 at 86,148,727, ctx 7 published tile 12428 over it 46 cycles later;
                                         #   182 primaries of 6 tiles never spawned in Y38). Sweep exits now land here, after the store.
    yield r8                             # yield()
    switchctx 65535                      # AI [386] (Alex): no 64-pass counter: every idle pass (no pooled ray, tile or sweep work) sleeps
    and r2, r2, 0                        #   65535 cycles, then polls RAYS_COMPLETED. An enabled interrupt wakes it early ([382]).
    and r2, r2, 0                        # AI [386]: filler (keeps every address unchanged)
    and r2, r2, 0                        # AI [386]: filler
    and r2, r2, 0
    and r2, r2, 0                        # AI [386]: filler
#AI[386]and r2, r2, 0                        # AI [135] (Alex): poll RAYS_COMPLETED only on every 64th idle pass of this core
#AI[386]add r2, r2, DONE_POLL_CNT            #   (all contexts share the count). The poll was ~62 requests/cycle into stack 0 in run 103.
#AI[386]atomadd r3, r2, 1
#AI[386]and r3, r3, 63
#AI[386]and r2, r2, 0
#AI[386]bne r3, r2, SPAWN_IDLE_SLEEP, true   # AI [385] (Alex): no pooled ray, tile or sweep work: sleep (63 of 64 passes; the 64th polls RAYS_COMPLETED)
#AI[385]    bne r3, r2, ray_done, true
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
#AI[292]    jmp r10, RECIPROCAL                  # float atten = reciprocal(len_sq)  -- result in r9 (clobbers r11-r14 and membits)
    add r8, r9, 0                        # AI [292] (Alex): the leaf [205] final pass (raytracer.cu kShadow: k = intensity * ndotL, no
    jmp r9, INV_SQRT                     #   distance falloff): atten = LIGHT_INTENSITY / sqrt(len_sq). The branch pass still had 1/len_sq
    lw r9, LIGHT_INTENSITY               #   and carried *= metallic, so pixels shaded by branch and leaf cores differed (Y40 frame).
    fpmul.32 r9, r9, r8                  # atten (INV_SQRT restored membits; r10-r14 clobbered)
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
#AI[292] fpmul.32 r13, r13, r12               # carried_r *= metallic   AI [292]: as leaf [205] (CUDA: throughput *= M every bounce)
    fpadd.32 r6, r6, r13                 # new carried_r = diffuse_r + carried_r * sr * metallic
    sw r6, r4, 0                         # store new carried_r
    lw r13, r4, 4                        # r13 = carried_g
    fpmul.32 r13, r13, r10               # carried_g *= sg
#AI[292] fpmul.32 r13, r13, r12               # carried_g *= metallic   AI [292]: as leaf [205] (CUDA: throughput *= M every bounce)
    fpadd.32 r7, r7, r13                 # new carried_g
    sw r7, r4, 4                         # store new carried_g
    lw r13, r4, 8                        # r13 = carried_b
    fpmul.32 r13, r13, r11               # carried_b *= sb
#AI[292] fpmul.32 r13, r13, r12               # carried_b *= metallic   AI [292]: as leaf [205] (CUDA: throughput *= M every bounce)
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
    lw r7, CLONE_TGT                     # AI [164]: a target set while flushing (spawner claim): context 0 takes it from here
    and r8, r8, 0                        #   (only then: parked cores otherwise behave as before)
#AI[286]beq r7, r8, FLUSH_PARK_WAIT, true
    beq r7, r8, FP_PARKED, true          # AI [286]: no target: a parked core still calls the hook (emergency poll)
    jmp r2, CLONE_IDLE_HOOK              #   the hook returns at once in contexts other than 0
    beq r15, r15, FLUSH_PARK_WAIT, true  # AI [286]
FP_PARKED:                               # AI [286] (Alex): parked: context 0 polls the emergency queue (CLONE_NO_TGT, PREVIOUSLY_IDLE = 1)
    lw r7, PARKED
    beq r7, r8, FLUSH_PARK_WAIT, false  # AI [285] (Alex): hint true -> false (taken 0.3% of 560917, Y36 6-18M)
    jmp r2, CLONE_IDLE_HOOK
FLUSH_PARK_WAIT:
    lw r8, LOCAL_QUEUE_FLUSHING
    and r7, r7, 0
    bne r8, r7, FLUSH_PARK, true
    beq r15, r15, ray_done, true
INF_LOOP:
    switchctx 65535                      # AI [386] (Alex): parked for the rest of the frame: sleep 65535 instead of yield (no interrupts served)
#AI[386]yield r8                            # yield()
    beq r15, r15, INF_LOOP, true         # goto inf_loop

AABB_INTERSECT: #do not use r4, r9. r0 = ray, r1 = node, r7 = 0
    and r7, r7, 0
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
#AI[228] fplt.32 r11, r12, r13               #   "tmin < tmax" and "epsilon < tmax" (was 2 compares + and per axis)
    fplt.32 r11, r13, r12               # AI [228]: r11 = 1 on MISS (tmax < tmin). Flat boxes (tmin == tmax) now hit
#AI[228] beq r7, r11, AABB_INTERSECT_RETURN, false  # if (tmax < EPSILON) return false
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
#AI[228] fplt.32 r11, r12, r13               # AI [109]: tmin already includes epsilon
    fplt.32 r11, r13, r12               # AI [228]: r11 = 1 on MISS (tmax < tmin). Flat boxes (tmin == tmax) now hit
#AI[228] beq r7, r11, AABB_INTERSECT_RETURN, false  # if (tmax < EPSILON) return false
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
#AI[228] fplt.32 r11, r12, r13               # AI [109]: tmin already includes epsilon
    fplt.32 r11, r13, r12               # AI [228]: r11 = 1 on MISS (tmax < tmin). Flat boxes (tmin == tmax) now hit
    beq r15, r15, AABB_INTERSECT_RETURN, true # return r11

COMPLETE_RAY: #Only register in use is r0. everything else is fair game.
                                        # AI [126]/[127] (Alex): RAYS_COMPLETED is the one completion counter. Every finished ray
                                        #   (primary / bounce / shadow, hit or miss) adds 1 exactly once, and only AFTER its result
                                        #   words are in DRAM: each exit below reads back its last result store (the load returns
                                        #   after the store; the RAW wait holds the increment) and then increments. Leaf: in
                                        #   SHADOW_RAY_OCCLUDED. The frame-end check compares it with MAX_RAYS.
    lhu r1, r0, 54                      # r1 = ray->pix_y
    mul r1, r1, 2560                    # r1 = pix_y * 2560
    lhu r2, r0, 52                      # r2 = ray->pix_x
    add r1, r2, r1                      # r1 = pix_y * 2560 + pix_x = pix_index #I have the pix index in r2
    sll r1, r1, 8                       # r1 = pix_index << 8 (each pixel has 256 bytes of results)
    lw r2, RAY_RESULT_HIGH              # r2 = RAY_RESULT_HIGH
    setmembits r2                        # set_address_bits(result_addr_high)
    lw r2, RAY_RESULT_LOW               # r2 = result_addr_low
    add r1, r2, r1                      # r1 = result_addr_low + pix_index
    lbu r2, r0, 60                      # r2 = ray->bounce_count
    sll r2, r2, 6                       # r2 = bounce_count << 6 (each bounce has 64 bytes)
    add r1, r1, r2                      # r1 = result_addr + pix_index + bounce_offset #I now have the address of the bounce + shadow array (4 16 byte packs)
    lbu r2, r0, 61                      # r2 = ray->light_id
    and r14, r14, 0                     # r14 = 0
    bne r2, r14, SHADOW_RAY, true       # if (ray->light_id != 0) goto shadow_ray
    or r13, r13, 0xFFFF             # r13 = 0xFFFFFFFF
    lw r2, r0, 56                       # r2 = ray->tri_index
    bne r13, r2, RAY_HIT_A_TRI_IN_COMPLETE, true  # if (ray->tri_index != 0xFFFFFFFF) goto RAY_HIT_A_TRI_IN_COMPLETE
    lbu r3, r0, 60                      # AI [163]: bounce_count, read before the slot is freed
    sb r14, r0, 63                      # ray->active_ray = 0
    xor r3, r3, 3                       # AI [163] (Alex): a miss at level b counts its whole subtree, 16 - 4b = 4*(3-b) + 4 (itself,
    sll r3, r3, 2                       #   its 3 shadow rays and the rest of the bounce chain, none of which are spawned), so
    add r3, r3, 4                       #   RAYS_COMPLETED reaches MAX_RAYS (16 per primary) exactly. Was +1.
    lw r1, RAYS_COMPLETED_HIGH          # AI [127]: RAYS_COMPLETED += miss: no result words to write
    setmembits r1
    lw r1, RAYS_COMPLETED_LOW
    atomadd_d r3, r1, r3
    lw r1, RAYS_IN_FLIGHT_HIGH         # AI [163] (Alex): this ray is done: rays in flight -1
    setmembits r1
    lw r1, RAYS_IN_FLIGHT_LOW
    atomadd_d r15, r1, -1
#AI[279]beq r15, r15, ray_done, true        # goto ray_done
#AI[Y34]beq r15, r15, RETIRED_DONE, true        # goto ray_done  # AI [279]: retired here
    beq r15, r15, ray_done, true        # AI [Y34]: [279] reverted

RAY_HIT_A_TRI_IN_COMPLETE: #r0 = ray, r1 = addr, r14 = 0
    lw r3, TRIANGLE_ARRAY_HIGH          # r3 = self.triangle_address_high
    setmembits r3                        # set_address_bits(tri_addr_high)
    lw r3, TRIANGLE_ARRAY_LOW           # r3 = tri_addr_low
    sll r2, r2, 5                       # r2 = tri_index << 5 (* 32 bytes per triangle)
    add r2, r2, r3                      # r2 = tri_addr_low + tri_offset #r2 = tri index
    lw_d r3, r2, 0                      # r3 = tri_red = load_dram_word(tri_addr_low) #tri_red
    lw_d r4, r2, 4                      # r4 = tri_green #tri_green
    lw_d r5, r2, 8                      # r5 = tri_blue #tri_blue
    lw_d r6, r2, 12                     # r6 = tri_roughness #tri_roughness
    sw r6, r0, 40                       # ray->leaf_node_starting_point = roughness (temp storage)
    lw_d r6, r2, 16                     # r6 = tri_metallic
    lw_d r7, r2, 20                     # r7 = norm_x
    lw_d r8, r2, 24                     # r8 = norm_y
    lw_d r9, r2, 28                     # r9 = norm_z
    sw r9, r0, 32                       # ray->inv_dz = norm_z (temp storage)
    lw r10, RAY_RESULT_HIGH             # AI [161]: was RAYS_COMPLETED_HIGH (same stack until [161] moved the counter). r10 = RAY_RESULT_HIGH (restore membits to result buffer)
    setmembits r10                       # set_address_bits(result_addr_high)
    sw_d r3, r1, 0                      # store_dram_word(result_addr_low, tri_red)
    sw_d r4, r1, 4                      # store_dram_word(result_addr_low + 4, tri_green)
    sw_d r5, r1, 8                      # store_dram_word(result_addr_low + 8, tri_blue)
    sw_d r6, r1, 12                     # AI [163]: store_dram_word(result_addr_low + 12, tri_metallic). Was +16 = light slot 1's red, which the
                                        #   unoccluded shadow ray overwrote (and an occluded one left as a fake light). +12 of slot 0 is free.
    lw r3, r0, 0                        # r3 = ray->ox //r3 = ox
    lw r4, r0, 12                       # r4 = ray->inv_dx
    lw r5, r0, 36                           # r5 = ray->t_max //r5 = tmax
    fpmul.32 r4, r4, r5                 # r4 = inv_dx * t_max... wait, this should be dx * t_max
    fpadd.32 r4, r4, r3                 # r4 = ox + dx * t_max = hit_x //r4 = hit_x
    lw r6, r0, 4                        # r6 = ray->oy //r6 = oy
    lw r10, r0, 16                      # r10 = ray->inv_dy... should be dy (offset 16)
    fpmul.32 r10, r10, r5               # r10 = dy * t_max
    fpadd.32 r10, r10, r6               # r10 = oy + dy * t_max = hit_y //r10 = hit_y
    lw r11, r0, 8                       # r11 = ray->oz //r11 - oz
    lw r12, r0, 20                      # r12 = ray->dz (offset 20)
    fpmul.32 r12, r5, r12               # r12 = t_max * dz
    fpadd.32 r12, r11, r12              # r12 = oz + dz * t_max = hit_z //r12 = hit_z
    lw r3, r0, 12                       # AI [207] (Alex): face the normal toward the incoming ray, as raytracer.cu (if dot(N, rd) > 0: N = -N).
    lw r5, r0, 16                       #   Without it a back-facing hit got ndotl clamped to 0 (black) and its bounce was pushed into the surface.
    lw r6, r0, 20                       #   r3/r5/r6/r11 are free here (ox/t_max/oy/oz no longer needed); r14 = 0
    fpmul.32 r3, r3, r7                 # dx * norm_x
    fpmul.32 r5, r5, r8                 # dy * norm_y
    fpmul.32 r6, r6, r9                 # dz * norm_z
    fpadd.32 r3, r3, r5
    fpadd.32 r3, r3, r6                 # r3 = dot(d, N)
    fplt.32 r3, r14, r3                 # r3 = (0.0 < dot)
    beq r3, r14, HIT_NORMAL_FACING, true
    fpsub.32 r7, r14, r7                # N = -N
    fpsub.32 r8, r14, r8
    fpsub.32 r9, r14, r9
    sw r9, r0, 32                       # GENERATE_BOUNCE_RAY reads norm_z back from word 32
HIT_NORMAL_FACING:
    lw r3, SHADOW_EPS                   # AI [207] (Alex): Poff = P + N * 0.1 (raytracer.cu SHADOW_EPS). Shadow and bounce rays start at Poff
    fpmul.32 r5, r7, r3                 #   (r4/r10/r12 are their origins below), so they no longer re-hit the triangle they leave.
    fpadd.32 r4, r4, r5                 #   ndotl and len_sq are taken from Poff too (raytracer.cu [207] does the same).
    fpmul.32 r5, r8, r3
    fpadd.32 r10, r10, r5
    fpmul.32 r5, r9, r3
    fpadd.32 r12, r12, r5               # r4/r10/r12 = Poff
    # light 0 -> slot 1: ndotl = norm_x * (lx - hit_x) + norm_y * (ly - hit_y) + norm_z * (lz - hit_z)
    lw r13, LIGHT0_X                    # r13 = light0.x
    fpsub.32 r13, r13, r4               # r13 = lx - hit_x
    fpmul.32 r13, r13, r7               # r13 = (lx - hit_x) * norm_x
    lw r14, LIGHT0_Y                    # r14 = light0.y
    fpsub.32 r14, r14, r10              # r14 = ly - hit_y
    fpmul.32 r14, r14, r8               # r14 = (ly - hit_y) * norm_y
    fpadd.32 r13, r13, r14              # r13 = norm_x*(lx-hit_x) + norm_y*(ly-hit_y)
    lw r14, LIGHT0_Z                    # r14 = light0.z
    fpsub.32 r14, r14, r12              # r14 = lz - hit_z
    fpmul.32 r14, r14, r9               # r14 = (lz - hit_z) * norm_z
    fpadd.32 r13, r14, r13              # r13 = full ndotl for light 0
    and r14, r14, 0                     # r14 = 0 (for max with 0.0)
    fpminmax.32 r13, r13, r14, true     # ndotl = max(ndotl, 0.0)
    sw_d r13, r1, 28                    # store_dram_word(result_addr_low + 28, ndotl) -> slot 1 offset 12
    # light 1 -> slot 2
    lw r13, LIGHT1_X                    # r13 = light1.x
    fpsub.32 r13, r13, r4               # r13 = lx - hit_x
    fpmul.32 r13, r13, r7               # r13 = (lx - hit_x) * norm_x
    lw r14, LIGHT1_Y                    # r14 = light1.y
    fpsub.32 r14, r14, r10              # r14 = ly - hit_y
    fpmul.32 r14, r14, r8               # r14 = (ly - hit_y) * norm_y
    fpadd.32 r13, r13, r14              # r13 = norm_x*(lx-hit_x) + norm_y*(ly-hit_y)
    lw r14, LIGHT1_Z                    # r14 = light1.z
    fpsub.32 r14, r14, r12              # r14 = lz - hit_z
    fpmul.32 r14, r14, r9               # r14 = (lz - hit_z) * norm_z
    fpadd.32 r13, r14, r13              # r13 = full ndotl for light 1
    and r14, r14, 0                     # r14 = 0
    fpminmax.32 r13, r13, r14, true     # ndotl = max(ndotl, 0.0)
    sw_d r13, r1, 44                    # store_dram_word(result_addr_low + 44, ndotl) -> slot 2 offset 12
    # light 2 -> slot 3
    lw r13, LIGHT2_X                    # r13 = light2.x
    fpsub.32 r13, r13, r4               # r13 = lx - hit_x
    fpmul.32 r13, r13, r7               # r13 = (lx - hit_x) * norm_x
    lw r14, LIGHT2_Y                    # r14 = light2.y
    fpsub.32 r14, r14, r10              # r14 = ly - hit_y
    fpmul.32 r14, r14, r8               # r14 = (ly - hit_y) * norm_y
    fpadd.32 r13, r13, r14              # r13 = norm_x*(lx-hit_x) + norm_y*(ly-hit_y)
    lw r14, LIGHT2_Z                    # r14 = light2.z
    fpsub.32 r14, r14, r12              # r14 = lz - hit_z
    fpmul.32 r14, r14, r9               # r14 = (lz - hit_z) * norm_z
    fpadd.32 r13, r14, r13              # r13 = full ndotl for light 2
    and r14, r14, 0                     # r14 = 0
    fpminmax.32 r13, r13, r14, true     # ndotl = max(ndotl, 0.0)
    sw_d r13, r1, 60                    # store_dram_word(result_addr_low + 60, ndotl) -> slot 3 offset 12
    lw_d r13, r1, 60                    # AI [127]: read back the last result word (returns after the stores above landed)
    and r13, r13, 0                     #   RAW wait on it
    lw r1, RAYS_COMPLETED_HIGH          # AI [127]: RAYS_COMPLETED++ only after this ray's results are in DRAM
    setmembits r1
    lw r1, RAYS_COMPLETED_LOW
    atomadd_d r15, r1, 1
    lbu r3, r0, 60                      # AI [163] (Alex): rays in flight: -1 for this ray, +3 shadow rays, +1 bounce unless level 3
    add r2, r14, 2                      #   (one atomic: +3, or +2 at level 3). Added before the spawns, so the count never dips.
    xor r3, r3, 3
    beq r3, r14, HIT_INFLIGHT_ADD, false  # AI [285] (Alex): hint true -> false (taken 23.2% of 2371778, Y36 6-18M)
    add r2, r2, 1
HIT_INFLIGHT_ADD:
    add r2, r14, -1                     # AI [231] (Alex, Y1): a hit only finishes this ray: in flight -1 (the shadow and bounce rays it
                                        #   spawns go to the pool and count when a spawner starts them). Was +3 / +2 (r2 above).
    lw r1, RAYS_IN_FLIGHT_HIGH
    setmembits r1
    lw r1, RAYS_IN_FLIGHT_LOW
    atomadd_d r15, r1, r2
    # spawn 3 shadow rays into spawned ray pool
    lw r13, SPAWNED_RAY_POOL_HIGH       # r13 = self.new_ray_pool_high
    setmembits r13                       # set_address_bits(new_ray_pool_high)
                                        # AI [179]: no reservation (was count += 3, cap MAX_RAYS_IN_RAY_POOL); each slot claims a ticket
    lw r11, SPAWNED_RAY_POOL_LOW        # r11 = pool base
    add r11, r11, 4                     # r11 = pool + 4 (tail field)
    atomadd_d r9, r11, 64              # t = atomic_add_dram(tail, 64) - claim slot 0  (AI [179]: 64-byte slots, byte tickets)
    sw r9, r0, 44                       # AI [179]: t stashed in this ray's unused check_left word (the hit point holds r4, r10, r12)
    add r11, r11, 8                     # r11 = pool + 12 (data start)
    lw r13, SPAWNED_RAY_POOL_MASK       # r13 = mask
    and r9, r9, r13                     # r9 = tail & mask
    add r13, r11, r9                    # r13 = slot_base for slot 0
WAIT_FOR_SLOT_0_TO_OPEN:
    lw_d r11, r13, 32                   # AI [179]: slot.seq (32-bit word at +32; was the ready byte at +31)
    lw r9, r0, 44                       # t
    beq r11, r9, SLOT_0_MINE, true    # free for this lap
    jmp r9, RELAX3_R9                   # AI [179]: relax() = 3 switchctx
    beq r15, r15, WAIT_FOR_SLOT_0_TO_OPEN, true
SLOT_0_MINE:
    # store shadow ray 0 (light 0): origin = hit point, direction = light0 - hit
    sw_d r4, r13, 0                     # store_dram_word(slot_base, hit_x)
    sw_d r10, r13, 4                    # store_dram_word(slot_base + 4, hit_y)
    sw_d r12, r13, 8                    # store_dram_word(slot_base + 8, hit_z)
    lw r11, LIGHT0_X                    # r11 = light0.x
    fpsub.32 r11, r11, r4               # r11 = light0.x - hit_x = sdx
    sw_d r11, r13, 12                   # store_dram_word(slot_base + 12, sdx)
    lw r11, LIGHT0_Y                    # r11 = light0.y
    fpsub.32 r11, r11, r10              # r11 = light0.y - hit_y = sdy
    sw_d r11, r13, 16                   # store_dram_word(slot_base + 16, sdy)
    lw r11, LIGHT0_Z                    # r11 = light0.z
    fpsub.32 r11, r11, r12              # r11 = light0.z - hit_z = sdz
    sw_d r11, r13, 20                   # store_dram_word(slot_base + 20, sdz)
    lw r11, r0, 52                      # r11 = pix_x | (pix_y << 16) packed
    sw_d r11, r13, 24                   # store_dram_word(slot_base + 24, pix_xy)
    add r9, r14, 1                      # r9 = light_id 1
    sb_d r9, r13, 29                    # store light_id
    lb r11, r0, 60                      # r11 = ray->bounce_count
    sb_d r11, r13, 28                   # store bounce_count
    lw r9, r0, 44                       # t
    add r9, r9, 1                       # AI [179] (Alex): publish: store seq = t + 1 (was: ready byte +31 = 1)
    sw_d r9, r13, 32
    lw r9, SPAWNED_RAY_POOL_LOW
    add r9, r9, 8
    atomadd_d r15, r9, 1                # announce: count++
    # claim slot 1
    lw r11, SPAWNED_RAY_POOL_LOW        # r11 = pool base
    add r11, r11, 4                     # r11 = pool + 4 (tail field)
    atomadd_d r9, r11, 64              # t = atomic_add_dram(tail, 64) - claim slot 1  (AI [179]: 64-byte slots, byte tickets)
    sw r9, r0, 44                       # AI [179]: t stashed in this ray's unused check_left word (the hit point holds r4, r10, r12)
    add r11, r11, 8                     # r11 = pool + 12 (data start)
    lw r13, SPAWNED_RAY_POOL_MASK       # r13 = mask
    and r9, r9, r13                     # r9 = tail & mask
    add r13, r11, r9                    # r13 = slot_base for slot 1
WAIT_FOR_SLOT_1_TO_OPEN:                # AI fix [77] removed a switchctx here (run 44); [179] has one by Alex's choice: switchctx never parks a
                                        #   context (only yield does), so getowner cannot freeze a producer mid-push
    lw_d r11, r13, 32                   # AI [179]: slot.seq (32-bit word at +32; was the ready byte at +31)
    lw r9, r0, 44                       # t
    beq r11, r9, SLOT_1_MINE, true    # free for this lap
    jmp r9, RELAX3_R9                   # AI [179]: relax() = 3 switchctx
    beq r15, r15, WAIT_FOR_SLOT_1_TO_OPEN, true
SLOT_1_MINE:
    # store shadow ray 1 (light 1)
    sw_d r4, r13, 0                     # store_dram_word(slot_base, hit_x)
    sw_d r10, r13, 4                    # store_dram_word(slot_base + 4, hit_y)
    sw_d r12, r13, 8                    # store_dram_word(slot_base + 8, hit_z)
    lw r11, LIGHT1_X                    # r11 = light1.x
    fpsub.32 r11, r11, r4               # r11 = light1.x - hit_x
    sw_d r11, r13, 12                   # store sdx
    lw r11, LIGHT1_Y                    # r11 = light1.y
    fpsub.32 r11, r11, r10              # r11 = light1.y - hit_y
    sw_d r11, r13, 16                   # store sdy
    lw r11, LIGHT1_Z                    # r11 = light1.z
    fpsub.32 r11, r11, r12              # r11 = light1.z - hit_z
    sw_d r11, r13, 20                   # store sdz
    lw r11, r0, 52                      # r11 = pix_xy
    sw_d r11, r13, 24                   # store pix_xy
    add r9, r14, 2                      # r9 = light_id 2
    sb_d r9, r13, 29                    # store light_id
    lb r11, r0, 60                      # r11 = ray->bounce_count
    sb_d r11, r13, 28                   # store bounce_count
    lw r9, r0, 44                       # t
    add r9, r9, 1                       # AI [179] (Alex): publish: store seq = t + 1 (was: ready byte +31 = 1)
    sw_d r9, r13, 32
    lw r9, SPAWNED_RAY_POOL_LOW
    add r9, r9, 8
    atomadd_d r15, r9, 1                # announce: count++
    # claim slot 2
    lw r11, SPAWNED_RAY_POOL_LOW        # r11 = pool base
    add r11, r11, 4                     # r11 = pool + 4 (tail field)
    atomadd_d r9, r11, 64              # t = atomic_add_dram(tail, 64) - claim slot 2  (AI [179]: 64-byte slots, byte tickets)
    sw r9, r0, 44                       # AI [179]: t stashed in this ray's unused check_left word (the hit point holds r4, r10, r12)
    add r11, r11, 8                     # r11 = pool + 12 (data start)
    lw r13, SPAWNED_RAY_POOL_MASK       # r13 = mask
    and r9, r9, r13                     # r9 = tail & mask
    add r13, r11, r9                    # r13 = slot_base for slot 2
WAIT_FOR_SLOT_2_TO_OPEN:
    lw_d r11, r13, 32                   # AI [179]: slot.seq (32-bit word at +32; was the ready byte at +31)
    lw r9, r0, 44                       # t
    beq r11, r9, SLOT_2_MINE, true    # free for this lap
    jmp r9, RELAX3_R9                   # AI [179]: relax() = 3 switchctx
    beq r15, r15, WAIT_FOR_SLOT_2_TO_OPEN, true
SLOT_2_MINE:
    # store shadow ray 2 (light 2)
    sw_d r4, r13, 0                     # store hit_x
    sw_d r10, r13, 4                    # store hit_y
    sw_d r12, r13, 8                    # store hit_z
    lw r11, LIGHT2_X                    # r11 = light2.x
    fpsub.32 r11, r11, r4               # r11 = light2.x - hit_x
    sw_d r11, r13, 12                   # store sdx
    lw r11, LIGHT2_Y                    # r11 = light2.y
    fpsub.32 r11, r11, r10              # r11 = light2.y - hit_y
    sw_d r11, r13, 16                   # store sdy
    lw r11, LIGHT2_Z                    # r11 = light2.z
    fpsub.32 r11, r11, r12              # r11 = light2.z - hit_z
    sw_d r11, r13, 20                   # store sdz
    lw r11, r0, 52                      # r11 = pix_xy
    sw_d r11, r13, 24                   # store pix_xy
    add r9, r14, 3                      # r9 = light_id 3
    sb_d r9, r13, 29                    # store light_id
    lb r11, r0, 60                      # r11 = ray->bounce_count
    sb_d r11, r13, 28                   # store bounce_count
    lw r9, r0, 44                       # t
    add r9, r9, 1                       # AI [179] (Alex): publish: store seq = t + 1 (was: ready byte +31 = 1)
    sw_d r9, r13, 32
    lw r9, SPAWNED_RAY_POOL_LOW
    add r9, r9, 8
    atomadd_d r15, r9, 1                # announce: count++
    lb r11, r0, 60                      # r11 = bounce_count (the check below reads it)
    # if (ray->bounce_count > 2) { ray->active_ray = 0; goto ray_done; }
    add r13, r14, 3                     # r13 = 3 (max bounce threshold + 1)
    bne r13, r11, GENERATE_BOUNCE_RAY, true  # if bounce_count != 3 goto GENERATE_BOUNCE_RAY
    sb r14, r0, 63                      # ray->active_ray = 0
                                        # AI [126]: RAYS_COMPLETED++ removed here; this ray was already counted in COMPLETE_RAY
#AI[279]beq r15, r15, ray_done, true        # goto ray_done
#AI[Y34]beq r15, r15, RETIRED_DONE, true        # goto ray_done  # AI [279]: retired here
    beq r15, r15, ray_done, true        # AI [Y34]: [279] reverted

GENERATE_BOUNCE_RAY:
    # load 3 random floats from random table
    lw r1, RANDOM_TABLE_HIGH            # r1 = self.random_table_addr_high
    setmembits r1                        # set_address_bits(random_table_high)
    lw r1, RANDOM_TABLE_LOW             # r1 = random_table_low
    atomadd_d r2, r1, 16               # r2 = atomic_add_dram(random_table_low, 16) - advance index by 16 (not 12 as in C, TODO?)
    lw r3, RANDOM_TABLE_MASK            # r3 = mask
    and r2, r2, r3                      # r2 = index & mask
    add r1, r1, 4                       # r1 = random_table_low + 4 (skip count field)
    add r1, r1, r2                      # r1 = &random_table[index]
    lw_d r2, r1, 0                      # r2 = random1 (raw bits)
    lw_d r3, r1, 4                      # r3 = random2 (raw bits)
    lw_d r6, r1, 8                      # r6 = random3 (raw bits)
    # convert raw bits to float in [-0.5, 0.5):
    # mask mantissa to [1.0, 2.0) then subtract 1.5
    add r1, r14, 0x7F                   # r1 = 0x7F (exponent for 1.0)
    sll r1, r1, 23                      # r1 = 0x3F800000 (and_mask: clears sign+exp, keeps mantissa)
    lw r5, RANDOM_FLOAT_AND_MASK         # r5 = 0x3F800000 (or_mask: forces exponent to 127)
    or r2, r1, r2                      # r2 |= or_mask (clear top bits)
    or r3, r1, r3                      # r3 |= or_mask
    or r6, r1, r6                      # r6 |= or_mask
    and r2, r2, r5                       # r2 &= and_mask (force to [1.0, 2.0))
    and r3, r3, r5                       # r3 &= and_mask
    and r6, r6, r5                       # r6 &= and_mask
    lw r1, ONE_POINT_FIVE               # r1 = 1.5f
    fpsub.32 r2, r2, r1                 # random1 -= 1.5 -> [-0.5, 0.5)
    fpsub.32 r3, r3, r1                 # random2 -= 1.5
    fpsub.32 r6, r6, r1                 # random3 -= 1.5
    # update ray fields for bounce
    lb r5, r0, 60                       # r5 = ray->bounce_count
    add r5, r5, 1                       # bounce_count += 1
    sb r5, r0, 60                       # ray->bounce_count = bounce_count
    sb r14, r0, 62                      # ray->ray_depth = 0
    sw r14, r0, 44                      # ray->check_left = 0
    sw r14, r0, 48                      # ray->check_right = 0
                                        # AI fix [51]: word 40 is zeroed below, after roughness is read back (it held roughness until then)
    or r1, r1, 0xFFFF                   # r1 = 0xFFFFFFFF (no hit sentinel) NOTE: r1 still holds 1.5, this sign-extends
    sw r1, r0, 56                       # ray->tri_index = 0xFFFFFFFF
    # update ray origin to hit point
    sw r4, r0, 0                        # ray->ox = hit_x
    sw r10, r0, 4                       # ray->oy = hit_y
    sw r12, r0, 8                       # ray->oz = hit_z
    # compute reflected direction: d' = d - 2*dot(d,n)*n
    lw r9, r0, 32                       # r9 = norm_z (stored earlier at offset 32)
    lw r4, r0, 12                       # r4 = ray->dx
    lw r10, r0, 16                      # r10 = ray->dy
    lw r12, r0, 20                      # r12 = ray->dz
    fpmul.32 r1, r7, r4                 # r1 = norm_x * dx
    fpmul.32 r5, r8, r10                # r5 = norm_y * dy
    fpmul.32 r11, r9, r12              # r11 = norm_z * dz
    fpadd.32 r1, r1, r5                 # r1 = norm_x*dx + norm_y*dy
    fpadd.32 r1, r1, r11               # r1 = dot(d, n)
    fpadd.32 r1, r1, r1                 # r1 = 2 * dot(d, n)
    fpmul.32 r11, r1, r7               # r11 = 2*dot * norm_x
    fpsub.32 r4, r4, r11               # r4 = dx - 2*dot*norm_x (reflected dx)
    fpmul.32 r11, r1, r8               # r11 = 2*dot * norm_y
    fpsub.32 r10, r10, r11             # r10 = dy - 2*dot*norm_y (reflected dy)
    fpmul.32 r11, r1, r9               # r11 = 2*dot * norm_z
    fpsub.32 r12, r12, r11             # r12 = dz - 2*dot*norm_z (reflected dz)
    # apply roughness perturbation: bdx = reflected_d + random * roughness
    lw r11, r0, 40                      # r11 = roughness (stored at offset 40 earlier)
    sw r14, r0, 40                      # AI fix [51]: ray->leaf_node_starting_point = 0 now that roughness has been read (r14 = 0)
    fpmul.32 r2, r2, r11               # random1 *= roughness
    fpmul.32 r3, r3, r11               # random2 *= roughness
    fpmul.32 r6, r6, r11               # random3 *= roughness
    fpadd.32 r4, r2, r4                 # bdx = reflected_dx + random1
    fpadd.32 r10, r3, r10              # bdy = reflected_dy + random2
    fpadd.32 r12, r6, r12              # bdz = reflected_dz + random3
    # normalize bdx, bdy, bdz via inv_sqrt
    fpmul.32 r1, r4, r4                 # r1 = bdx * bdx
    fpmul.32 r2, r10, r10              # r2 = bdy * bdy
    fpmul.32 r3, r12, r12               # r3 = bdz * bdz
    fpadd.32 r1, r1, r3                 # r1 = bdx^2 + bdz^2
    fpadd.32 r1, r1, r2                 # r1 = len_sq = bdx^2 + bdy^2 + bdz^2
    # save registers that INV_SQRT will clobber, set up call
    add r5, r8, 0                       # r5 = norm_y (save before INV_SQRT clobbers r8)
    add r6, r9, 0                       # r6 = norm_z (save before INV_SQRT clobbers r9)
    add r2, r10, 0                      # r2 = bdy (save)
    add r3, r12, 0                      # r3 = bdz (save)
    add r8, r1, 0                       # r8 = len_sq (INV_SQRT input)
    jmp r9, INV_SQRT                    # r8 = inv_sqrt(len_sq), returns in r8
    # r8 now = inv_sqrt result
    fpmul.32 r2, r2, r8                 # bdy *= inv_sqrt
    fpmul.32 r3, r3, r8                 # bdz *= inv_sqrt
    fpmul.32 r4, r4, r8                 # bdx *= inv_sqrt
    # check flip: if dot(bd, n) < 0, flip to keep ray above surface
    fpmul.32 r9, r7, r4                 # r9 = norm_x * bdx
    fpmul.32 r10, r2, r5                # r10 = norm_y * bdy (r5=norm_y saved above)
    fpmul.32 r11, r6, r3               # r11 = norm_z * bdz (r6=norm_z saved above)
    fpadd.32 r9, r9, r10               # r9 = norm_x*bdx + norm_y*bdy
    fpadd.32 r9, r9, r11               # r9 = check = dot(bd, n)
    and r10, r10, 0                     # r10 = 0 (for comparison with 0.0)
    fplt.32 r11, r9, r10                   # r11 = (check < 0.0)
    #AI[223] bne r11, r10, SKIP_FLIP, true       # if check >= 0 skip flip 
    beq r11, r10, SKIP_FLIP, true       # AI [223] (Alex): skip the flip when check >= 0 (r11 = 0). The bne skipped it when check < 0, so
                                        #   every bounce went into the surface and re-hit its own point (X17: 97.6% of bounce-1 hits).
    # flip: bd -= 2*dot(bd,n)*n
    fpadd.32 r9, r9, r9                 # r9 = 2 * check
    fpmul.32 r10, r7, r9               # r10 = 2*check * norm_x
    fpmul.32 r11, r5, r9               # r11 = 2*check * norm_y
    fpmul.32 r12, r6, r9               # r12 = 2*check * norm_z
    fpsub.32 r4, r4, r10               # bdx -= 2*check*norm_x
    fpsub.32 r2, r2, r11               # bdy -= 2*check*norm_y
    fpsub.32 r3, r3, r12               # bdz -= 2*check*norm_z
SKIP_FLIP:
    sw r4, r0, 12                       # ray->dx = bdx
    sw r2, r0, 16                       # ray->dy = bdy
    sw r3, r0, 20                       # ray->dz = bdz
    lw r12, INFINITY                    # r12 = 0x7F7FFFFF (float_max)
    sw r12, r0, 36                      # ray->t_max = float_max
    # compute reciprocals for inv_dx, inv_dy, inv_dz
    add r9, r4, 0                       # r9 = bdx (RECIPROCAL input)
    jmp r10, RECIPROCAL                 # r9 = reciprocal(bdx)
    sw r9, r0, 24                       # ray->inv_dx = reciprocal(bdx)
    add r9, r2, 0                       # r9 = bdy
    jmp r10, RECIPROCAL                 # r9 = reciprocal(bdy)
    sw r9, r0, 28                       # ray->inv_dy = reciprocal(bdy)
    add r9, r3, 0                       # r9 = bdz
    jmp r10, RECIPROCAL                 # r9 = reciprocal(bdz)
    sw r9, r0, 32                       # ray->inv_dz = reciprocal(bdz)
    # AI fix [94]: the bounce ray goes into the spawned-ray pool like the shadow rays, instead of restarting here at the global root.
    #   A drain context that restarted it had to push it into the root main queue (an upstream edge): run 64 showed exactly these
    #   rays (bounce 1, depth 1) closing the deadlock loop. Pool rays are injected only by the spawn-only context ([94] part 3).
    lw r13, SPAWNED_RAY_POOL_HIGH
    setmembits r13
    lw r13, SPAWNED_RAY_POOL_LOW
    add r13, r13, 4                     # &tail  AI [179]: seq ring, no reservation (was count += 1, cap MAX_RAYS_IN_RAY_POOL)
    atomadd_d r11, r13, 64              # t (64-byte slots)
    sw r11, r0, 44                      # t stashed in the ray's unused check_left word
    lw r9, SPAWNED_RAY_POOL_MASK
    and r11, r9, r11
    add r13, r11, r13
    add r13, r13, 8                     # slot base = pool + 12 + tail
    and r14, r14, 0
BOUNCE_SLOT_WAIT:
    lw_d r11, r13, 32                   # slot.seq
    lw r9, r0, 44
    beq r11, r9, BOUNCE_SLOT_MINE, true
    jmp r9, RELAX3_R9                   # AI [179]: relax() = 3 switchctx
    beq r15, r15, BOUNCE_SLOT_WAIT, true
BOUNCE_SLOT_MINE:
    lw r11, r0, 0
    sw_d r11, r13, 0                    # ox (hit point)
    lw r11, r0, 4
    sw_d r11, r13, 4
    lw r11, r0, 8
    sw_d r11, r13, 8
    lw r11, r0, 12
    sw_d r11, r13, 12                   # dx (bounce direction; the consumer normalizes and recomputes 1/d)
    lw r11, r0, 16
    sw_d r11, r13, 16
    lw r11, r0, 20
    sw_d r11, r13, 20
    lw r11, r0, 52
    sw_d r11, r13, 24                   # pix_xy
    lb r11, r0, 60
    sb_d r11, r13, 28                   # bounce_count
    sb_d r14, r13, 29                   # light_id = 0
    lw r9, r0, 44                       # t
    add r9, r9, 1                       # AI [179] (Alex): publish: store seq = t + 1 (was: ready byte +31 = 1)
    sw_d r9, r13, 32
    lw r9, SPAWNED_RAY_POOL_LOW
    add r9, r9, 8
    atomadd_d r15, r9, 1                # announce: count++
    sb r14, r0, 63                      # this context's ray is done
    beq r15, r15, ray_done, true

SHADOW_RAY:
    sll r3, r2, 4                       # r3 = light_id << 4 (each shadow slot is 16 bytes)
    add r1, r1, r3                      # r1 = result_addr_low + shadow * 16 (advance to correct shadow slot)
    lw r4, r0, 56                       # r4 = ray->tri_index
    or r13, r14, 0xFFFF             # r13 = 0xFFFFFFFF
    beq r13, r4, SHADOW_RAY_MUST_BE_CALCULATED, true  # if (ray->tri_index == 0xFFFFFFFF) ray missed, calc lighting
    # ray hit something - shadow is blocked, store 1.0 as len_sq sentinel
    lw r4, ONE                          # r4 = 0x3F800000 = 1.0f
    sw_d r4, r1, 12                     # store_dram_word(result_addr_low + 12, 1.0) - blocked sentinel
    lw_d r4, r1, 12                     # AI [127]: read back the result word, RAW wait, then count
    and r4, r4, 0
    lw r1, RAYS_COMPLETED_HIGH          # AI [127]: RAYS_COMPLETED++ only after this ray's results are in DRAM
    setmembits r1
    lw r1, RAYS_COMPLETED_LOW
    atomadd_d r15, r1, 1
    lw r1, RAYS_IN_FLIGHT_HIGH         # AI [163] (Alex): this ray is done: rays in flight -1
    setmembits r1
    lw r1, RAYS_IN_FLIGHT_LOW
    atomadd_d r15, r1, -1
    sb r14, r0, 63                      # ray->active_ray = 0
#AI[279]beq r15, r15, ray_done, true        # goto ray_done
#AI[Y34]beq r15, r15, RETIRED_DONE, true        # goto ray_done  # AI [279]: retired here
    beq r15, r15, ray_done, true        # AI [Y34]: [279] reverted
SHADOW_RAY_MUST_BE_CALCULATED:
    # ray missed (unobstructed) - compute light contribution
    lw_d r6, r1, 12                     # r6 = ndotl = load_dram_word(result_addr_low + 12)
    add r2, r2, -1                      # shadow = light_id - 1 (0-indexed)
    mul r2, r2, 24                      # shadow *= 24 (bytes per light struct)
    add r2, r2, LIGHT0_X               # r2 = &light_array[shadow] (base of this light)
    # load color (offsets 12,16,20 = r,g,b given our x,y,z,r,g,b layout)
    lw r3, r2, 12                       # r3 = light_r
    lw r4, r2, 16                       # r4 = light_g
    lw r5, r2, 20                       # r5 = light_b
    fpmul.32 r3, r3, r6                 # light_r *= ndotl
    fpmul.32 r4, r4, r6                 # light_g *= ndotl
    fpmul.32 r5, r5, r6                 # light_b *= ndotl
    sw_d r3, r1, 0                      # store_dram_word(result_addr_low, light_r)
    sw_d r4, r1, 4                      # store_dram_word(result_addr_low + 4, light_g)
    sw_d r5, r1, 8                      # store_dram_word(result_addr_low + 8, light_b)
    # compute squared distance from hit point to light position
    lw r3, r2, 0                        # r3 = light_x (position, offset 0)
    lw r4, r2, 4                        # r4 = light_y
    lw r5, r2, 8                        # r5 = light_z
    lw r6, r0, 0                        # r6 = ray->ox (hit point origin)
    lw r7, r0, 4                        # r7 = ray->oy
    lw r8, r0, 8                        # r8 = ray->oz
    fpsub.32 r3, r3, r6                 # r3 = light_x - ox
    fpsub.32 r4, r4, r7                 # r4 = light_y - oy
    fpsub.32 r5, r5, r8                 # r5 = light_z - oz
    fpmul.32 r3, r3, r3                 # r3 = (light_x - ox)^2
    fpmul.32 r4, r4, r4                 # r4 = (light_y - oy)^2
    fpmul.32 r5, r5, r5                 # r5 = (light_z - oz)^2
    fpadd.32 r3, r3, r4                 # r3 = dx^2 + dy^2
    fpadd.32 r3, r3, r5                 # r3 = len_sq = dx^2 + dy^2 + dz^2
    sw_d r3, r1, 12                     # store_dram_word(result_addr_low + 12, len_sq)
    lw_d r3, r1, 12                     # AI [127]: read back the last result word, RAW wait, then count
    and r3, r3, 0
    lw r1, RAYS_COMPLETED_HIGH          # AI [127]: RAYS_COMPLETED++ only after this ray's results are in DRAM
    setmembits r1
    lw r1, RAYS_COMPLETED_LOW
    atomadd_d r15, r1, 1
    lw r1, RAYS_IN_FLIGHT_HIGH         # AI [163] (Alex): this ray is done: rays in flight -1
    setmembits r1
    lw r1, RAYS_IN_FLIGHT_LOW
    atomadd_d r15, r1, -1
    sb r14, r0, 63                      # ray->active_ray = 0
                                        # AI [126]: RAYS_COMPLETED++ removed here; this ray was already counted in COMPLETE_RAY
#AI[279]beq r15, r15, ray_done, true        # goto ray_done
#AI[Y34]beq r15, r15, RETIRED_DONE, true     # AI [279]: retired here
    beq r15, r15, ray_done, true        # AI [Y34]: [279] reverted

RECIPROCAL:
    lw r11, NEG_MAX                     # r11 = 0x80000000
    and r12, r11, r9                    # r12 = sign bit
    xor r11, r11, 0xFFFF                # r11 = 0x7FFFFFFF
    and r11, r11, r9                    # r11 = |x|
    srl r13, r11, 23                    # r13 = exp (from |x|, NO sign pollution)
    sub r13, r13, 253                   # r13 = 254 - exp = new_exp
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

INV_SQRT:
    srl r10, r8, 11                     # r10 = index = len_sq >> 11 (top 15 bits as table index)
    lw r11, INV_SQRT_TABLE_HIGH         # r11 = inv_sqrt_table_high
    setmembits r11, r11                 # swap membits (r11 = old membits, membits = INV_SQRT_TABLE_HIGH)
    lw r12, INV_SQRT_TABLE_LOW          # r12 = inv_sqrt_table_low
    srl r13, r8, 23
    sub r13, r13, 380                    # AI [204] (Alex): r13 = 380 - E (imm sub is imm - rs). Was 381: for an odd input exponent (len_sq in
                                         #   [1,2), [4,8), ...) the seed came out 2x too big and the Newton step returned -1/sqrt(x), so camera
                                         #   rays with len_sq < 2 (inside the 1280 px circle) and many bounce rays pointed backwards
    srl r13, r13, 1
    sll r13, r13, 23
    and r10, r10, 0x1FFF
    sll r10, r10, 2                     # r10 = index << 2 (* 4 bytes per entry)
    add r12, r12, r10                   # r12 = &inv_sqrt_table[index]
    lw_d r12, r12, 0                    # r12 = est = load_dram_word(table_addr)
    or r12, r12, r13
    lw r13, HALF                        # r13 = 0.5f
    fpmul.32 r13, r13, r8              # r13 = 0.5 * len_sq
    lw r14, ONE_POINT_FIVE              # r14 = 1.5f
    fpmul.32 r13, r13, r12             # r13 = 0.5 * len_sq * est
    fpmul.32 r13, r13, r12             # r13 = 0.5 * len_sq * est * est
    fpsub.32 r8, r14, r13              # r8 = 1.5 - 0.5*len_sq*est*est
    fpmul.32 r8, r8, r12               # r8 = est * (1.5 - 0.5*len_sq*est*est) = refined inv_sqrt
    setmembits r11                      # restore old membits (r11 holds saved value)
    jmp r15, r9                              # return (result in r8)    

#UNCONDITIONAL JUMP

EAT_RAY_INTERRUPT: #working with r6-r14
    add r4, r8, 0                           # r4 = return address (saved from r8 by caller convention)
    and r14, r14, 0                         # r14 = 0 (zero register)
    add r6, r14, 32                         # AI [115]: take pipe 32, else 33 (was 32 + my parity: senders always use 32, and the
    add r10, r14, EAT_GATE_32            # AI [388] (Alex): mailbox gate. Several contexts can reach this handler for one waiting
    atomadd r9, r10, 1                   #   message (it was a nonblock check, then a block pop); the one that lost the race then spun
    bne r9, r14, EAT_TRY_33, false       #   on block on an empty mailbox (Y73: ~5,000 contexts; at the end of the frame getowner never
                                         #   completed on claiming cores). Old value 0 wins; only the holder checks and pops; it releases
                                         #   right after the pop (r10 = the gate address), or at once if the mailbox is empty.
    nonblock r7, r6                         #   dedicated context 15 is odd). An odd worker that finds a request on 32 also takes it,
    bne r14, r7, EAT_RAY_HAVE, false  # and the `intena r6` on exit then leaves 32 enabled for it.   AI [285] (Alex): hint true -> false (taken 22.2% of 47967903, Y36 6-18M)
    sw r14, EAT_GATE_32                  # AI [388]: 32 empty: release its gate
EAT_TRY_33:                              # AI [388]
    add r6, r14, 33
    add r10, r14, EAT_GATE_33            # AI [388]
    atomadd r9, r10, 1
    bne r9, r14, EAT_NONE, false         # AI [388]: another context is serving 33
    nonblock r7, r6
    bne r14, r7, EAT_RAY_HAVE, false  # AI [285] (Alex): hint true -> false (taken 18.7% of 37331988, Y36 6-18M)
    sw r14, EAT_GATE_33                  # AI [388]: 33 empty: release its gate
EAT_NONE:                                # AI [388]
    jmp r15, r4                             # return (nothing waiting)
EAT_RAY_HAVE:
    intdis r6                               # disable_interrupts(channel)
CONTINUE_WITH_EAT_RAY_INTERRUPT:
    block r7, r6                                # r7 = blocking_recv(channel) (full flit value)
    sw r14, r10, 0                       # AI [388]: popped: release the gate (r10 = EAT_GATE_32 or EAT_GATE_33)
    add r8, r7, 0
    lw r9, FWD_CNT                          # AI [231] (Alex, Y1): one more forward request this window (idle rule)
    add r9, r9, 1
    sw r9, FWD_CNT
    srl r13, r7, 17                         # r13 = node_id = flit >> 17
    lw r9, ROOT_NODE_ID              # r9 = self.node_id (sender side)
    beq r13, r9, NODE_IDS_MATCH, true      # if node_id == sender_node_id goto NODE_IDS_MATCH
    add r9, r9, 8192
    beq r13, r9, NODE_IDS_MATCH, true      # if node_id == receiver_node_id goto NODE_IDS_MATCH
reject_ray_interrupt:
    add r10, r14, 8                         # r10 = wrong_core = 8 (reject code)
    sll r10, r10, 24                        # r10 = wrong_core << 24
    and r11, r8, 0xF                       # r11 = requester's thread_id. AI fix [171]: from r8, the saved request word (was r7, which
    srl r12, r8, 4                          #   NODE_IDS_MATCH overwrites with LOCAL_QUEUE_FLUSHING: a flushing core sent this reply to core 0, ctx = flag & 0xF,
                                            #   and the real requester never got a reply; the 1-slot reply mailbox of core 0 then jammed the mesh (C4 9.46M, C5 3.14M)).
                                            #   AI fix [47]: r12 = request >> 4 (core id in low 13 bits; was `and r12, r7, 0xFFF0`, which kept only 12
    sll r12, r12, 19                        #   bits, so WRONG_CORE rejects for cores >= 4096 went to core - 4096)
    srl r12, r12, 13                        # r12 = core_id << 6 (channel position), same as the ACK/REJECT paths
    add r11, r11, 16                        # r11 = self.thread_id + 16 (send channel)
    or r11, r12, r11                        # r11 = destination flit (channel | thread_id)
    sendflit r10, r11                       # send_flit(wrong_core << 24, dest) (reject: wrong node)
    intena r6                               # enable_interrupts(channel)
    jmp r15, r4                             # return

#UNCONDITIONED BRANCH

NODE_IDS_MATCH:
    lw r7, LOCAL_QUEUE_FLUSHING             # r7 = *(self.local_queue_flushing)
    bne r14, r7, reject_ray_interrupt, false # if flushing_queue != 0 goto reject_ray_interrupt
    lbu r9, r0, 63                          # r7 = ray->active_ray (byte at ray+63)
    add r7, r0, 0                           # r9 = local_queue = ray base address
#AI[232] bne r14, r14, RECEIVE_RAY_DATA, false   # AI fix: never taken. Was 'beq r14, r9' = deposit straight into the interrupted context's ray slot when inactive, without setting r1/word40; the interrupted code then overwrote or mis-started it. Always go through the local queue.   AI [232] (Alex): never taken / no-op, removed
    lw r10, ROOT_NODE_ID             # r10 = sender node id
    beq r13, r10, SENDER_QUEUE_EAT_RAY_INTERRUPT, true  # if node_id == sender goto SENDER_QUEUE
    add r9, r14, LOCAL_RAY_QUEUE              # r9 = receiver ray queue base address
    add r9, r9, 1036
    beq r15, r15, CHECK_IF_SPACE_IN_QUEUE, true  # unconditional goto CHECK_IF_SPACE_IN_QUEUE
SENDER_QUEUE_EAT_RAY_INTERRUPT: 
    add r9, r14, LOCAL_RAY_QUEUE                # r9 = sender ray queue base address
CHECK_IF_SPACE_IN_QUEUE:
#AI[270]    add r10, r9, 2072                       # AI fix [124]: r10 = &used (slots taken and not yet freed by their consumer). Space was
#AI[270]    atomadd r7, r10, 1                      #   checked on count, which a consumer decrements BEFORE copying the slot, so a producer
#AI[270]    add r9, r9, 8                           #   could reuse the slot being copied (run 94: torn ray, r1 odd, panic at 4.95M).
#AI[270]    add r12, r14, 16                        # r12 = 16 (max queue entries)
#AI[270]    bgt r12, r7, SPACE_COUNT_UP, true     # if old_used < 16: reserve
#AI[270]    atomadd r7, r10, -1                     # full: undo
    add r7, r9, 12                          # AI [270] (Alex): try_push. Claim a free slot (state 0 -> 1) with atomadd; a claim wins
    add r12, r9, 1036                       #   only on old == 0, else it is undone. No free slot: reject (a false "full" is allowed).
LQ_PUSH_SCAN:
    lw r10, r7, 44                          # peek the slot state
    bne r10, r14, LQ_PUSH_NEXT, true
    add r10, r7, 44
    atomadd r11, r10, 1                     # try to claim
    beq r11, r14, LQ_PUSH_WON, true
    atomadd r11, r10, -1                    # lost the race: undo
LQ_PUSH_NEXT:
    add r7, r7, 64
    bgt r12, r7, LQ_PUSH_SCAN, true
    add r7, r14, 7                          # r7 = reject_ray = 7 (reject code)
    sll r7, r7, 24                          # r7 = reject_ray << 24
    srl r9, r8, 4                       # r9 = core_id high nibble
    sll r9, r9, 19
    srl r9, r9, 13                           # r9 = high nibble shifted to channel position
    and r8, r8, 0xF                         # r8 = core_id low nibble (thread_id)
    add r8, r8, 16                          # r8 = thread_id + 16 (send channel)
    or r9, r9, r8                           # r9 = destination flit
    sendflit r7, r9                         # send_flit(reject_ray << 24, dest) (queue full)
    getclk r7                               # AI [231] (Alex, Y1): BUSY: 3 rejects within Y1_REJ_WIN (75K) -> ask for help. REJ_T1 = time   AI [Y34] (Alex): Y16r reject rule restored ([273] 5-reject rule removed); [271] fix kept
    lw r9, REJ_T1                          #   of the reject two before this one, REJ_T2 = the previous one (accepted rays in between
    lw r10, REJ_T2                     #   do not reset it). The request goes out from the next worker in ray_done (NL_WANT_REQ).
    sw r10, REJ_T1
    sw r7, REJ_T2
    beq r9, r14, REJ_CNT_KEEP, false  # fewer than 3 rejects so far   AI [285] (Alex): hint true -> false (taken 45.6% of 125201, Y36 6-18M)
    sub r9, r7, r9
    lw r10, Y1_REJ_WIN
    blte r10, r9, REJ_CNT_KEEP, true        # the 3rd-last is older than the window
    sw r14, REJ_T1                         # start over after asking
    sw r14, REJ_T2
    add r9, r14, 1
    sw r9, NL_WANT_REQ
REJ_CNT_KEEP:
    intena r6                               # enable_interrupts(channel)
    jmp r15, r4                             # return
LQ_PUSH_WON:                                # AI [270]: r7 = my slot
    add r9, r9, 8
    atomadd r11, r9, 1                      # count++ (claimed, not yet freed)
RECEIVE_RAY_DATA:
    add r9, r14, 5                          # r9 = ray_ack = 5 (ack code)
    sll r9, r9, 24                          # r9 = ray_ack << 24
    or r9, r9, r15                          # r9 = ray_ack << 24 | self (thread_id in low bits)
    srl r10, r8, 4
    sll r10, r10, 19
    srl r10, r10, 13
    and r8, r8, 0xF                         # r8 = core_id low nibble (thread_id)
    add r8, r8, 16                          # r8 = thread_id + 16 (send channel)
    or r10, r10, r8                         # r10 = destination flit
    sendflit r9, r10                        # send_flit(ray_ack << 24 | self, dest) (signal ready to receive)
    and r8, r15, 0xF                        # r8 = self.thread_id (receive channel low bits)
#AI[232] add r8, r8, 0                           # AI fix: read ray data from the data mailbox (thread_id), not 16+thread_id   AI [232] (Alex): never taken / no-op, removed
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
#AI[270]    sw r12, r7, 44                          # slot[44] = ray_data[11]   AI [270]: word 11 is the slot state now (block r12 still takes the flit)
    block r9, r8                            # r9  = ray_data[12]
    block r10, r8                           # r10 = ray_data[13]
    block r11, r8                           # r11 = ray_data[14]
    block r12, r8                           # r12 = ray_data[15]
    sw r9, r7, 48                           # slot[48] = ray_data[12]
    sw r10, r7, 52                          # slot[52] = ray_data[13]
    sw r11, r7, 56                          # slot[56] = ray_data[14]
    sw r12, r7, 60                          # slot[60] = ray_data[15]
#AI[270]    add r9, r14, 1                          # AI fix [83]: publish the slot only after all 16 words arrived (count was bumped first,
#AI[270]    sb r9, r7, 63                           #   and ray_done could copy a half-written slot). Consumers wait for byte 63.
    add r9, r7, 44                          # AI [270]: publish (state +64) after all 16 words are in
    atomadd r9, r9, 64
    intena r6                               # enable_interrupts(channel)
    jmp r15, r4                             # return


# ---------------------------------------------------------------------------------------------
# AI [53] CORE CLONING (static-copy donation). See AI_AUTOMATED_CHANGES.txt [53] for the protocol.
# CLONE_IDLE_HOOK: called from the idle path with link r2. Context 0 only. Returns with r14 = 0.
#   Clobbers r3-r13 and membits.
# ---------------------------------------------------------------------------------------------
CLONE_IDLE_HOOK:
    and r14, r14, 0
    and r3, r15, 0xF
    bne r3, r14, CLONE_HOOK_RET, true    # context 0 only
    lw r3, CLONE_TGT                     # AI [162]: a recruit request (set by context 15) is waiting for me
    beq r3, r14, CLONE_NO_TGT, true
    add r4, r14, CLONE_TAKEN
    atomadd r4, r4, 1                    # take it; context 15 times out untaken ones with the same counter
    bne r4, r14, CLONE_HOOK_RET2, false  # context 15 won: it NACKs and clears the slot   AI [285] (Alex): hint true -> false (taken 0.0% of 125, Y36 6-18M)
    lw r3, LOCAL_QUEUE_FLUSHING          # AI [164]: set by a spawner claim: a busy core, so skip the quick check and drain
    and r9, r9, 0
    bne r3, r14, CLONE_DRAIN_START, true  # AI [285] (Alex): hint false -> true (taken 96.0% of 125, Y36 6-18M)
    beq r15, r15, CLONE_HAVE_TARGET, true
CLONE_NO_TGT:
    lw r3, PREVIOUSLY_IDLE
    bne r3, r14, CLONE_EMERG_POLL, false # AI [162]: registered idle: look at the emergency queue
    beq r15, r15, CLONE_HOOK_RET, true   # AI [186b] (Alex): the idle check + registration below now runs on context 15 (IDLE15_CHECK):
                                         # AI [232] (Alex): the old idle check + idle-tree registration below was unreachable since [186b]/[198]: removed
                                         #   context 0 is drain-only and was often stuck pushing, so it never reached this. Code kept.
#AI[232] getclk r3                            # AI [84]: no idle registration during warm-up. Before rays reach the deep leaves every core
#AI[232] lw r4, CLONE_WARMUP                  #   looks idle, so hot leaf nodes donated almost all their cores to the root
#AI[232] blte r3, r4, CLONE_HOOK_RET, true    #   (run 50: node 4 down to 1 owner with a full queue, node 5 to 13 of 94).
#AI[232] getclk r3
#AI[232] lw r4, LAST_OBSERVED_CYCLE
#AI[232] sub r3, r3, r4                       # cycles since the last idle check
#AI[232] lw r5, IDLE_WINDOW
#AI[232] blte r3, r5, CLONE_HOOK_RET, true    # check at most once per IDLE_WINDOW
#AI[232] getclk r4
#AI[232] sw r4, LAST_OBSERVED_CYCLE
#AI[232] lw r4, CLONE_WARMUP_DONE             # AI [136b]: set once reached on this core: skip the DRAM read from then on
#AI[232] bne r4, r14, CLONE_WARMUP_PASSED, true   # AI [136c]: a flag in the not-downloaded area (0 at power-up; a clone reboot keeps it)
#AI[232] lw r3, RAYS_COMPLETED_HIGH           # AI [136]: warm-up counted in work, not cycles. With the memory model the boot takes ~750K
#AI[232] setmembits r3                        #   cycles, so the 400K-cycle CLONE_WARMUP ended before any ray existed and nearly every leaf
#AI[232] lw r3, RAYS_COMPLETED_LOW            #   registered idle; hot leaf nodes were donated away (run 103: node 4 89 -> 29 owners).
#AI[232] lw_d r3, r3, 0                       #   No idle registration until CLONE_WARMUP_RAYS rays have completed (checked once per IDLE_WINDOW).
#AI[232] lw r4, RAY_QUEUE_HIGH
#AI[232] setmembits r4                        # leave membits as the scan path below does
#AI[232] add r4, r14, 1000                    # AI [136c]: CLONE_WARMUP_RAYS as an immediate: data below the DO-NOT-INCLUDE line is never
#AI[232] bgt r4, r3, CLONE_HOOK_RET, true     #   downloaded, so the .data 1000 read as 0 and the gate never held (run 105)
#AI[232] add r4, r14, 1
#AI[232] sw r4, CLONE_WARMUP_DONE             # AI [136b]: reached: never poll again
#AI[232] CLONE_WARMUP_PASSED:
    # AI [59]: idle = no context holds an active ray AND my DRAM queue is empty, at CLONE_IDLE_MAX_RAYS consecutive
    #   checks (one per IDLE_WINDOW). Counting rays started (the [53] test) marked busy leaves idle: one leaf ray can
    #   occupy a context for tens of thousands of cycles.
    # AI [186] (Alex): idle = my SRAM local queues (even + receiver) AND my DRAM queue are empty, at CLONE_IDLE_MAX_RAYS consecutive
    #   checks. Contexts holding rays no longer count: a context stuck pushing into a full downstream queue held its ray for
    #   millions of cycles, so busy-looking cores on nodes with no incoming work never registered (X1: 7582 branch cores, 17 idle).
    #   Registering never drains: a drain starts only when a recruit request arrives or an emergency entry is taken.
#AI[232] add r6, r14, LOCAL_RAY_QUEUE
#AI[232] lw r7, r6, 8                         # even local queue count
#AI[232] bne r7, r14, CLONE_NOT_IDLE, false
#AI[232] lw r7, r6, 1044                      # receiver local queue count
#AI[232] bne r7, r14, CLONE_NOT_IDLE, false
#AI[232] lw r3, RAY_QUEUE_HIGH
#AI[232] setmembits r3
#AI[232] lw r3, RAY_QUEUE_LOW
#AI[232] lw_d r4, r3, 8                       # my DRAM queue count
#AI[232] bgt r4, r14, CLONE_NOT_IDLE, false   # work waiting: busy
#AI[186]     and r6, r6, 0
#AI[186]     add r6, r6, RAY_ARRAY
#AI[186]     add r8, r14, 16
#AI[186] CLONE_IDLE_SCAN:
#AI[186]     lbu r7, r6, 63
#AI[186]     bne r7, r14, CLONE_NOT_IDLE, false   # a context holds a ray: busy
#AI[186]     add r6, r6, 64
#AI[186]     add r8, r8, -1
#AI[186]     bne r8, r14, CLONE_IDLE_SCAN, true
#AI[186]     lw r3, RAY_QUEUE_HIGH
#AI[186]     setmembits r3
#AI[186]     lw r3, RAY_QUEUE_LOW
#AI[186]     lw_d r4, r3, 8                       # my DRAM queue count
#AI[186]     bgt r4, r14, CLONE_NOT_IDLE, false   # work waiting: busy
#AI[186]     lw r4, TILE_IS_ACTIVE                # AI fix [69]: a core with a partly spawned tile is not idle
#AI[186]     beq r4, r14, CLONE_IDLE_TILE_OK, false
#AI[186]     lw r4, TILE_DATA_COUNT
#AI[186]     sll r4, r4, 16                       # AI [122]: count = low 16 bits
#AI[186]     srl r4, r4, 16
#AI[186]     add r5, r14, 255
#AI[186]     blte r4, r5, CLONE_NOT_IDLE, false
#AI[232] CLONE_IDLE_TILE_OK:
#AI[232] lw r5, CLONE_IDLE_STREAK
#AI[232] add r5, r5, 1
#AI[232] sw r5, CLONE_IDLE_STREAK
#AI[232] lw r4, CLONE_IDLE_MAX_RAYS           # (now: consecutive idle checks required)
#AI[232] bgt r4, r5, CLONE_HOOK_RET, true     # not idle long enough yet
#AI[232] lw_d r4, r3, 24                      # owners of my node's queue
#AI[232] add r5, r14, 1
#AI[232] blte r4, r5, CLONE_HOOK_RET, true    # sole owner: never donate (the node would be orphaned)
#AI[232] add r3, r14, 1
#AI[232] sw r3, PREVIOUSLY_IDLE               # register once
#AI[232] jmp r13, MY_IDLE_LEAF                # AI [162]: register in my 16x16 region's idle-tree leaf queue (was the global pool, [53])
#AI[232] jmp r13, IDLE_LEAF_ADDR              # membits + r10 = queue base
#AI[232] add r5, r10, 4                       # AI [179] (Alex): idle-tree leaf queue as a per-slot sequence ring. Entry = {core u16 at +0,
#AI[232] atomadd_d r6, r5, 4                  #   seq u16 at +2} (was valid u16): s = t / 4 mod 2^16; 1024 entries.
#AI[232] srl r7, r6, 2                        # r7 = s
#AI[232] sll r7, r7, 16
#AI[232] srl r7, r7, 16
#AI[232] and r6, r6, 0xFFF                    # 1024 slots x 4 bytes
#AI[232] add r6, r6, r10
#AI[232] add r6, r6, 20                       # my slot
#AI[232] CLONE_ENQ_WAIT:
#AI[232] lhu_d r5, r6, 2                      # seq
#AI[232] beq r5, r7, CLONE_ENQ_MINE, true     # free for this lap
#AI[232] jmp r9, RELAX3_R9                   # AI [179]: relax() = 3 switchctx (shared, saves SRAM: the image must end below the node table at 19968)
#AI[232] beq r15, r15, CLONE_ENQ_WAIT, true
#AI[232] CLONE_ENQ_MINE:
#AI[232] srl r5, r15, 4                       # core = me
#AI[232] or r5, r5, 0x4000                    # AI [191]: bit 14 = a branch core's entry
#AI[232] add r7, r7, 1                        # AI [179] (Alex): publish with a plain store of the whole entry: {core, seq = s + 1}
#AI[232] sll r7, r7, 16
#AI[232] or r7, r7, r5
#AI[232] sw_d r7, r6, 0                       # slot = core | (s + 1) << 16
#AI[232] add r5, r10, 8
#AI[232] atomadd_d r7, r5, 1                  # count++ (published after the slot is written)
#AI[232] beq r15, r15, CLONE_HOOK_RET, true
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
    blte r7, r14, CLONE_HOOK_RET2, true
    add r4, r14, CLONE_BUSY
    atomadd r4, r4, 1                    # the clone slot (shared with context 15's recruit handler)
    bne r4, r14, CLONE_HOOK_RET2, false  # taken: a recruit request holds it   AI [285] (Alex): hint true -> false (taken 3.3% of 30, Y36 6-18M)
    jmp r13, EMERG_CLAIM                 # AI [211] (Alex): one drainer per waiting emergency entry
    bne r5, r14, EP_CLAIMED, false  # AI [285] (Alex): hint true -> false (taken 0.0% of 29, Y36 6-18M)
    sw r14, CLONE_BUSY
    beq r15, r15, CLONE_HOOK_RET2, true
EP_CLAIMED:
    add r4, r14, 1
    sll r4, r4, 28                       # target: the emergency queue. Nothing is popped until the switch is certain.
    sw r4, CLONE_TGT
    sw r4, CLONE_TAKEN                   # mine (context 15 never times it out)
CLONE_HAVE_TARGET:
    and r9, r9, 0                        # r9 = 0: core not stopped yet
#AI[186]     jmp r13, CLONE_SAFE_CHECK            # quick check before draining   AI [186] (Alex): no quick check: a recruit or an emergency entry always drains (stuck rays finish in the drain)
CLONE_DRAIN_START:                       # AI [164]: entry for a spawner claim (r9 = 0)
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
    bne r6, r14, CLONE_DRAIN_WAIT, true
    add r6, r14, GRAB_FROM_TILE_ATOMADDER # AI fix [96]: take the tile-grab gate first. Context 15 (spawn-only [94]) can hold getowner in
    atomadd r6, r6, 1                    #   the tile path, and a second getowner trips the ownership assert (run 66: core 6175, cycle 2.02M).
    bne r6, r14, CLONE_DRAIN_WAIT, false  # gate busy: retry (its holder resets it to 0)   AI [285] (Alex): hint true -> false (taken 0.0% of 106, Y36 6-18M)
    lhu r7, TILE_IS_ACTIVE               # AI [186] (Alex): return a partly spawned tile before the safety check (the [185] code: the gate
    beq r7, r14, CDT_DONE, false  # is held and [185] stops spawning during a drain, so the count is frozen)   AI [285] (Alex): hint true -> false (taken 0.9% of 106, Y36 6-18M)
    lw r7, TILE_DATA_COUNT
    sll r7, r7, 16
    srl r7, r7, 16                       # next ray number
    add r10, r14, 255
    bgt r7, r10, CDT_DONE, true          # exhausted or already closed (e.g. by a [185] claim): nothing to return
    add r7, r14, TILE_DATA_COUNT
    atomadd r7, r7, 0x4000               # close it ([122])
    sll r7, r7, 16
    srl r7, r7, 16                       # rays 0 .. r7-1 are spawned
    bgt r7, r10, CDT_DONE, false  # AI [285] (Alex): hint true -> false (taken 0.0% of 1, Y36 6-18M)
    lw r6, TILE_QUEUE_HIGH
    setmembits r6
    lw r6, TILE_QUEUE_LOW
    add r8, r6, 4
    atomadd_d r8, r8, 4                  # tail (bytes)
    add r10, r14, 0x7FFF
    add r10, r10, 0x7FFF
    add r10, r10, 1                      # 0xFFFF
    and r8, r8, r10
    add r8, r6, r8                       # slot = tile queue + 12 + (tail & 0xFFFF)
CDT_SLOT:
    lbu_d r10, r8, 15
    bne r10, r14, CDT_SLOT, false  # previous lap's entry not taken yet   AI [285] (Alex): hint true -> false (taken 0.0% of 1, Y36 6-18M)
    lw r10, TILE_DATA_COUNT
    srl r10, r10, 16                     # tile index
    sh_d r10, r8, 12
    sb_d r7, r8, 14                      # rays already spawned
    add r10, r14, 1
    sb_d r10, r8, 15                     # valid
    add r8, r6, 8
    atomadd_d r8, r8, 1                  # tile count++
CDT_DONE:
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
    beq r7, r6, CLONE_TICKET_WAIT_GOT, true   # AI [218] (Alex): 3 switchctx between ticket reads (was a bare lw_d/bne spin: X15 24M stack-4 reads per 1M cyc)
#AI[381] switchctx 150                        # AI [378] (Alex): one sleep of 150 cycles replaces the chain of 3 switchctx
    switchctx 250                        # AI [381] (Alex): longer sleep for 1 lane. Y68 vs Y65: the [378] sleeps were shorter than the old chains took on a 1-lane core (each plain switchctx waited a round of the other contexts), so idle passes ran 81% more often (old 3-chain ~270 cycles)
    beq r15, r15, CLONE_TICKET_WAIT, true   # AI [378]: return / retry right after the sleep
    switchctx                            # AI [378]: unreachable filler (keeps every address unchanged)
    switchctx                            # AI [378]: unreachable filler (keeps every address unchanged)
CLONE_TICKET_WAIT_GOT:
    add r4, r3, 20
    add r7, r14, -8192
    atomadd_d r8, r4, r7                 # writer: lock -= 8192
CLONE_WRITER_WAIT:
    lw_d r8, r4, 0
    bne r8, r7, CLONE_WRITER_WAIT, false  # wait for readers to drain   AI [285] (Alex): hint true -> false (taken 0.0% of 106, Y36 6-18M)
    lw_d r9, r3, 24                      # owner_count
    lw r12, PARKED                       # AI [286] (Alex): a parked core already left this node: no owner checks
    bne r12, r14, CLONE_OWN_OK, false
    lw r12, CLONE_MIN_OWNERS             # AI fix [72]: never leave a node with fewer owners than this (checked under the writer lock;
    blte r9, r12, CLONE_LAST_OWNER, false #   the registration-time check races when many owners of one node donate at once)
CLONE_OWN_OK:                            # AI [286]
    lw r12, CLONE_TGT                    # AI [162]: emergency target: pop only now (writer lock held, every check passed)
    srl r12, r12, 28
    add r13, r14, 1
    bne r12, r13, CLONE_TGT_READY, false  # AI [285] (Alex): hint true -> false (taken 0.9% of 106, Y36 6-18M)
    jmp r13, EMERG_UNCLAIM               # AI [211]: my claim ends here (r6 only; EMERG_POP sets its own membits)
    jmp r13, EMERG_POP                   # r5 = q + 1, or 0 (uses r5-r8 and membits)
    lw r12, RAY_QUEUE_HIGH
    setmembits r12
    beq r5, r14, CLONE_POP_EMPTY, true  # another core took the last entry: release and resume   AI [285] (Alex): hint false -> true (taken 85.7% of 105, Y36 6-18M)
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
#AI[287]lw r5, PARKED                        # AI [286] (Alex): a parked core was taken off the branch count when it parked
#AI[287]bne r5, r14, CSR_CNT_DONE, false
#AI[287]jmp r13, BR_CNT_ADDR                 # AI [189]: I leave this branch node for good (reboot follows): my stack's branch count--
#AI[287]atomadd_d r11, r10, -1               #   (r9-r13 are not read again before the reboot; membits are set below)
                                         # AI [287] (Alex): BR_CNT (the branch-core count) is no longer kept: nothing enforces BR_CAP,
                                         #   so the 3 DRAM atomics per switch (leave --, copy ++, first boot ++) are gone. CLONESTAT
                                         #   branch_cores is now counted by the simulator from core state.
CSR_CNT_DONE:                            # AI [286]
    lw r5, CLONE_TGT                     # AI [162]
    add r6, r14, 1                       # AI [286]: park target: park instead of rebooting
    sll r6, r6, 26
    beq r5, r6, RESERVE_PARK, false
    srl r6, r5, 30
    beq r6, r14, CLONE_EMERG_BOOT, true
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
    and r3, r3, 0
    setmembits r3                        # boot table (initialize_core: 20000 + core*8) is in stack 0
    beq r15, r15, CLONE_COPY_CORE, true
CLONE_EMERG_BOOT:
    and r3, r3, 0
    setmembits r3
    and r5, r5, 0xFFFF                   # emergency / swept node q: copy its boot template (main.rs, + q*8)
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
    lw_d r6, r5, 0                       # requester's node_id
    lw_d r7, r5, 4                       # requester's is_branch | index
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
    and r0, r0, 0                        # AI [58]: the bootloader's `and r0; setmembits r0` back-to-back reads a stale r0 (no forwarding
                                         #   into setmembits), so r0 must already be 0 when we jump there
    beq r15, r15, 0, true                # reboot through the bootloader (context 0 owns the core, all others parked)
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
    sw r14, GRAB_FROM_TILE_ATOMADDER     # release the tile gate (as CLONE_FAIL)
    beq r15, r15, FLUSH_PARK, true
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
    add r6, r14, LOCAL_RAY_QUEUE
    lw r7, r6, 8                         # even local queue count
    bne r7, r14, CLONE_FAIL, false
    lw r7, r6, 1044                      # AI [162]: receiver local queue too (Alex: 0 rays in SRAM; the [49] NOTE is out of date since [75])
    bne r7, r14, CLONE_FAIL, false
    lw r7, REQ_ACTIVE                    # AI [162]: a context waits for a recruit reply: never switch under it
    bne r7, r14, CLONE_FAIL, false
    lw r7, TILE_IS_ACTIVE                # AI fix [69]: never donate while holding a partly spawned tile (its pixels would be lost)
    beq r7, r14, CLONE_SAFE_TILE_OK, false
    lw r7, TILE_DATA_COUNT
    sll r7, r7, 16                       # AI [122]: count = low 16 bits
    srl r7, r7, 16
    add r8, r14, 255
    blte r7, r8, CLONE_FAIL, false
CLONE_SAFE_TILE_OK:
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
    jmp r8, RELAX3_R8                   # AI [179]: relax() = 3 switchctx (shared, saves SRAM: the image must end below the node table at 19968)
    beq r15, r15, EMERG_POP_WAIT, true
EMERG_POP_READY:
    add r8, r5, 8191                     # AI [179] (Alex): free the entry for the next lap: seq = s + 1 + 8191 = s + 8192
    lhu_d r5, r7, 0                      # q
    sh_d r8, r7, 2                       # 16-bit store of seq (after q is read)
    add r5, r5, 1
EMERG_POP_RET:
    jmp r15, r13
RELAX3_R8:                              # AI [179]: relax() for the sequence rings, link r8 (callers pass a register they do not need)
#AI[381] switchctx 150                        # AI [378] (Alex): one sleep of 150 cycles replaces the chain of 3 switchctx
    switchctx 250                        # AI [381] (Alex): longer sleep for 1 lane. Y68 vs Y65: the [378] sleeps were shorter than the old chains took on a 1-lane core (each plain switchctx waited a round of the other contexts), so idle passes ran 81% more often (old 3-chain ~270 cycles)
    jmp r15, r8                          # AI [378]: return / retry right after the sleep
DRAIN_IDLE_SLEEP:                        # AI [382] (Alex): a drain-only context (below SPAWN_CTX_MIN) with nothing in its local or DRAM queue sleeps before its next pass (Y70 10-13M: the NOT_FLUSHING_CORE count poll was ~half of all DRAM requests, 63% far). Uses the 2 filler words of RELAX3_R8 (addresses unchanged). An enabled interrupt wakes it early.
#AI[384] switchctx 300
    switchctx 1500                       # AI [384] (Alex: only N changes): drain-only idle sleep 1500 (was 300): spawners still poll the DRAM queue; interrupts wake it
    beq r15, r15, ray_done, true         # AI [382]: back to the main loop as before
RELAX3_R9:                              # AI [179]: relax() for the sequence rings, link r9 (callers pass a register they do not need)
#AI[381] switchctx 150                        # AI [378] (Alex): one sleep of 150 cycles replaces the chain of 3 switchctx
    switchctx 250                        # AI [381] (Alex): longer sleep for 1 lane. Y68 vs Y65: the [378] sleeps were shorter than the old chains took on a 1-lane core (each plain switchctx waited a round of the other contexts), so idle passes ran 81% more often (old 3-chain ~270 cycles)
    jmp r15, r9                          # AI [378]: return / retry right after the sleep
SPAWN_IDLE_SLEEP:                        # AI [385] (Alex): spawner contexts (4-14) with nothing to spawn sleep here (RELAX3_R9's 2 filler words, no address moves);
    switchctx 1000                       #   an enabled interrupt wakes it early ([382]). Y71: the spawners' idle loop (DRAM count poll at NOT_FLUSHING_CORE) was ~43% of DRAM-side requests
    beq r15, r15, ray_done, true
RELAX3_R10:                              # AI [179]: relax() for the sequence rings, link r10 (callers pass a register they do not need)
#AI[381] switchctx 150                        # AI [378] (Alex): one sleep of 150 cycles replaces the chain of 3 switchctx
    switchctx 250                        # AI [381] (Alex): longer sleep for 1 lane. Y68 vs Y65: the [378] sleeps were shorter than the old chains took on a 1-lane core (each plain switchctx waited a round of the other contexts), so idle passes ran 81% more often (old 3-chain ~270 cycles)
    jmp r15, r10                         # AI [378]: return / retry right after the sleep
    switchctx                            # AI [378]: unreachable filler (keeps every address unchanged)
    switchctx                            # AI [378]: unreachable filler (keeps every address unchanged)
                                         # AI [232]: CLONE_NOT_IDLE removed (only the dead block above jumped here)
#AI[232] CLONE_NOT_IDLE:
#AI[232] sw r14, CLONE_IDLE_STREAK            # AI [59]: busy at this check: restart the streak
#AI[232] beq r15, r15, CLONE_HOOK_RET, true
CLONE_DRAIN_GIVEUP:                      # AI [63]: could not drain in time: resume
    and r9, r9, 0                        # AI [162]: before getowner
CLONE_FAIL:                              # AI [162]: every abort. r9 = 1 if this context owns the core. A recruit gets its NACK, a swept
    and r14, r14, 0                      #   node goes on the emergency queue; an emergency target was never popped, so nothing is lost.
    lw r6, PARKED                        # AI [286] (Alex): a parked core keeps LOCAL_QUEUE_FLUSHING (its contexts stay parked)
    bne r6, r14, CF_KEEP_FLUSH, false
    sw r14, LOCAL_QUEUE_FLUSHING         # AI [63]: end the drain
CF_KEEP_FLUSH:                           # AI [286]
    beq r9, r14, CLONE_FAIL_RES, false  # AI [285] (Alex): hint true -> false (taken 17.4% of 109, Y36 6-18M)
    setctx 16                            # undo the getowner: make every context runnable again
    relinquish false
    sw r14, GRAB_FROM_TILE_ATOMADDER     # AI fix [96]: release the gate
CLONE_FAIL_RES:
    lw r7, CLONE_TGT
    srl r6, r7, 30
    beq r6, r14, CLONE_FAIL_Q, true
    jmp r13, RECRUIT_NACK_SEND
    beq r15, r15, CLONE_FAIL_CLR, true
CLONE_FAIL_Q:
    srl r6, r7, 29
    beq r6, r14, CLONE_FAIL_CLR, true    # emergency queue target: nothing was popped
    and r12, r7, 0xFFFF                  # swept node q: put it on the emergency queue (its flag stays set)
    jmp r13, EMERG_PUSH
CLONE_FAIL_CLR:
    jmp r13, EMERG_UNCLAIM               # AI [211]: give back an emergency claim (no-op without one)
    sw r14, CLONE_TGT
    sw r14, CLONE_TAKEN
    sw r14, CLONE_BUSY
    lw r6, PARKED                        # AI [286] (Alex): a parked core whose switch failed stays parked (and counted idle)
    beq r6, r14, CLONE_HOOK_RET2, true
    add r6, r14, 1
    sw r6, PREVIOUSLY_IDLE
    beq r15, r15, CLONE_HOOK_RET2, true
NL_TICK:                                 # AI [198] (Alex): node-load controller on context 15 (link r2; uses r4-r14; returns r3 = r14 = 0).
    and r14, r14, 0                      #   Replaces the per-core idle tests and the [143]/[188]/[B4] busy and growth triggers.
    getclk r5                            #   Every NL_SAMPLE_INT cycles: one sample of my node's DRAM queue (head, tail: 2 words of one
    lw r4, NL_NEXT                       #   header) into per-core averages; every NL_DECIDE_N samples: one decision (busy -> ask, idle
    bne r4, r14, NL_HAVE_NEXT, true      #   -> register, else drop a stale registration). Averages live in downloaded SRAM, so a
    srl r4, r15, 4                       #   rebooted clone starts from zero (it does not ask again until it has seen the backlog itself).
    mul r4, r4, 7                        # first call: spread the sampling phase over the chip by core id
    and r4, r4, 0x3FFF
    add r4, r5, r4
    sw r4, NL_NEXT
NL_HAVE_NEXT:
    bgt r4, r5, NL_RET, false  # AI [285] (Alex): hint true -> false (taken 0.1% of 1248370, Y36 6-18M)
    lw r6, NL_SAMPLE_INT
    add r4, r4, r6
    bgt r4, r5, NL_NEXT_OK, true
    add r4, r5, r6                       # fell behind (long handler): restart the period from now
NL_NEXT_OK:
    sw r4, NL_NEXT
    lw r5, PREVIOUSLY_IDLE               # AI [219] (Alex): keep the chip-wide idle-core count (IDLE_CNT = BR_CNT_LOW + 4, stack 0) in step
#AI[295]lw r7, 65404                         #   with my registration: SRAM 65404 = the value I last counted (fixed address, same in leaf and
    lw r7, 57212                         # AI [295]: 56 KB SRAM: top-of-SRAM slot moved down 8192 (was 65404)
    beq r5, r7, NL_IC_OK, true           #   branch images and not downloaded, so it survives clone reboots and role changes)
#AI[295]sw r5, 65404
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
                                         #   4. idle (tested before any growth ask; an idle core never asks, [233]): my DRAM queue empty, fewer than 3 forward
                                         #      requests and fewer than 3 rays started this window -> idle (PREVIOUSLY_IDLE) and look for busy entries nearest-first
                                         #      (guards at NL_IDLE_OK: not the sole owner, 500K residency after a move, 1000 rays completed, no context stuck pushing).
                                         #   5. working spawner (3+ rays started): post itself on the busy tree below 25K rays in flight, in 1 window of 4, while my
                                         #      region's busy ring is empty ([244b] / Y34). Otherwise unregister.
                                         #   The other busy triggers (3 full pulls / 50K, 3 rejects / 75K) are event-driven (pull path, reject handler).
    lw r7, 57208                         # AI [366] (Alex): chip-wide branch-core count BR_CNT (BR_CNT_LOW, stack 0), kept in step
    bne r7, r14, NL_BC_OK, true          #   lazily like IDLE_CNT: SRAM 57208 = 1 while this core is counted (fixed address, not
    add r7, r14, 1                       #   downloaded, so it survives clone reboots and role changes; the unused vector slot of
    sw r7, 57208                         #   pipe 30). A branch core counts itself once; the leaf firmware takes it off again.
    lw r7, BR_CNT_LOW
    setmembits r14                       # stack 0 (r14 = 0)
    atomadd_d r8, r7, 1
NL_BC_OK:
    lw r8, FWD_CNT                       # this window's counters, then start the next window
    lw r5, SPAWN_CNT
    sw r14, FWD_CNT
    sw r14, SPAWN_CNT
    lw r10, CLONE_TGT
    bne r10, r14, NL_RET, false  # a clone target is pending: decide later   AI [285] (Alex): hint true -> false (taken 0.0% of 1247571, Y36 6-18M)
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
    add r9, r6, 32612                    # AI [392] (Alex): + my receiver ring's backlog (RECV_QUEUE_OFF): a branch node backed up on
    lw_d r11, r9, 4                      #   rays coming back from its leaves never asked from the tick
    lw_d r9, r9, 0
    sub r11, r11, r9
    add r10, r10, r11                    #   main + receiver backlog bytes
    add r11, r14, 8192                   #   (tail - head) > 128 rays asks with the [244g] need probability (owners * rand12 < backlog
    blte r10, r11, NL_BK_DONE, true      #   bytes); a worker posts via NL_WANT_REQ -> CLONE_REQUEST (rule 2 and the cooldown apply).
    srl r11, r12, 4                      #   rand12 (r12 = rand16 stays for the rules below)
    mul r11, r11, r7                     #   owners * rand12 (r7 = owners)
    bgt r11, r10, NL_BK_DONE, true
    add r11, r14, 1
    sw r14, POST_GROW                    # AI [249]: a backlog post is not spawner growth
    sw r11, NL_WANT_REQ
NL_BK_DONE:
                                         # AI [233] (Alex): the idle test now comes FIRST and an idle core never asks. In [231] the >800
                                         #   growth ask ran first for every core, so idle cores with empty nodes recruited idle cores into
                                         #   those nodes and dropped their own idle registration (Y1: ~21K requests by 3M, ~1,750 leaf cores
                                         #   idle, too few spawners).
    bgt r4, r14, NL_Y1_GROW, false  # rays waiting in my DRAM queue: not idle   AI [285] (Alex): hint true -> false (taken 10.9% of 1247279, Y36 6-18M)
    add r10, r14, 2
    bgt r8, r10, NL_Y1_GROW, true        # 3 or more forward requests this window: not idle
    bgt r5, r10, NL_Y1_GROW, true        # AI [Y34] (Alex): Y16r branch idle rule: 3+ rays started this window = not idle ([279] reverted)
    beq r15, r15, NL_Y1_IDLE, true       # idle: register (below); never ask
NL_Y1_GROW:                              # working core: a spawner may post itself for growth ([244b], below); anything else is just not idle
    add r10, r14, 2                      # AI [244b]: spawner growth. With the [231] >800-idle ask gone, nothing grew the spawners: Y11 froze
    blte r5, r10, NL_UNREG, false  # at 1,065 branch cores from 1.25M with only ~18K rays in flight (cap 100K) and ~6,500 idle cores.   AI [285] (Alex): hint true -> false (taken 2.6% of 1247088, Y36 6-18M)
#AI[366]    lw r10, RAYS_IN_FLIGHT_HIGH          #   A working spawner (3+ rays started this window, r5 = SPAWN_CNT) posts itself on the busy tree
#AI[366]    setmembits r10                       #   while rays in flight are below INFLIGHT_CAP. CLONE_REQUEST still applies rule 2 (no post
#AI[366]    lw r10, RAYS_IN_FLIGHT_LOW           #   with 8+ contexts stuck pushing) and the per-core cooldown.
#AI[366]    lw_d r10, r10, 0
    lw r10, BR_CNT_LOW                   # AI [366] (Alex): grow toward a branch-core target instead of a rays-in-flight one:
    setmembits r14                       #   r10 = branch cores chip-wide (BR_CNT, stack 0; was rays in flight)
    lw_d r10, r10, 0
NL_GROW_OK:                              # AI [363] (Alex): Y43 growth rule back (grow only below 25K rays in flight, 1 window in 4); the [350]/[355] p = (100K - f) / 1M rule commented out
#AI[363]NL_GROW_OK:                              # AI [355] (Alex): post with p = (100K - rays in flight) / 1M = 1/10 * (100K - f) / 100K per window
#AI[355]NL_GROW_OK:                              # AI [350] (Alex): post with p = (100K - rays in flight) / 400K = 1/4 * (100K - f) / 100K per window
#AI[366]    add r11, r14, 25000                  # AI [Y34] (Alex): Y16r ramp restored ([276] removed): grow only below 25K rays in flight ([259])
    add r11, r14, 2500                   # AI [366] (Alex): grow only below 2500 branch cores (was 25K rays in flight), still 1 window in 4
    blte r11, r10, NL_UNREG, true
    and r11, r12, 3                      #   and in 1 window of 4 ([244i])
    bne r11, r14, NL_UNREG, true
#AI[363]    add r11, r14, 25000                  #   (the old rule was 1 window in 4 below 25K). r10 = rays in flight, r12 = rand16
#AI[363]    sll r11, r11, 2                      #   r11 = 100000 (immediates are 16-bit)
#AI[363]    sub r10, r11, r10                    #   r10 = 100000 - rays in flight
#AI[363]    blte r10, r14, NL_UNREG, true        #   100K or more in flight: no growth
#AI[355]    mul r10, r10, 41                     #   r10 = (100000 - f) * 41 / 256 = 16015 at f = 0, i.e. 65536 / 4 * (100000 - f) / 100000 (2% low)
#AI[355]    srl r10, r10, 8
#AI[363]    mul r10, r10, 67                     #   AI [355]: r10 = (100000 - f) * 67 / 1024 = 6542 at f = 0, i.e. 65536 / 10 * (100000 - f) / 100000 (0.2% low)
#AI[363]    srl r10, r10, 10
#AI[363]    blte r10, r12, NL_UNREG, true        #   post only when rand16 < r10
NL_GROW_POST:
#AI[364]    jmp r13, MY_IDLE_LEAF                #   and only while my region's busy ring is empty (nobody is waiting to be taken there), so the
    jmp r13, NODE_RING                   # AI [364] (Alex): the ring this growth post would go to (my node's home stack)
    jmp r13, IDLE_LEAF_ADDR              #   spawners grow at the rate idle cores actually move and leave no stale entries behind.
    lw_d r11, r10, 8
    bne r11, r14, NL_UNREG, true
    add r11, r14, 1
    sw r11, NL_WANT_REQ                  # a worker context posts (CLONE_REQUEST)
    sw r11, POST_GROW                    # AI [249]: this post is spawner growth
    beq r15, r15, NL_UNREG, true         # working: not idle
NL_Y1_IDLE:
NL_IDLE_OK:
    add r10, r14, 1
    blte r7, r10, NL_UNREG, false  # sole owner: never leaves   AI [285] (Alex): hint true -> false (taken 0.0% of 192, Y36 6-18M)
    getclk r5
    lw r4, CLONE_WARMUP
    blte r5, r4, NL_RET, false  # [84] warm-up, [100] residency after a clone boot, [192] 500K after a NACK   AI [285] (Alex): hint true -> false (taken 45.8% of 192, Y36 6-18M)
    lw r4, CLONE_WARMUP_DONE
    bne r4, r14, NL_WARM, true
    lw r6, RAYS_COMPLETED_HIGH           # [136]: no registration before 1000 rays have completed
    setmembits r6
    lw r6, RAYS_COMPLETED_LOW
    lw_d r6, r6, 0
    add r4, r14, 1000
    bgt r4, r6, NL_RET, false  # AI [285] (Alex): hint true -> false (taken 0.0% of 3, Y36 6-18M)
    add r4, r14, 1
    sw r4, CLONE_WARMUP_DONE
NL_WARM:
    lw r5, PUSH_WAIT                     # AI [244d]: a core with contexts stuck pushing (holding tickets) cannot drain, so it is
    bne r5, r14, NL_UNREG, false  # not idle: Y11 2M had 727 cores holding a picked busy entry they could not act on (714 with   AI [285] (Alex): hint true -> false (taken 1.9% of 104, Y36 6-18M)
                                         #   9-12 contexts pushing); the entry was lost when context 15 timed the target out.
    add r5, r14, 1
    sw r5, PREVIOUSLY_IDLE               # AI [244]: idle (counted in IDLE_CNT); there is no idle-tree entry any more
NL_PK_START:                             # AI [244] (Alex): busy tree. An idle core no longer waits on an idle tree: it looks for busy
    add r4, r14, CLONE_BUSY              #   cores (who post themselves, CLONE_REQUEST) nearest-first, takes one entry, and becomes a copy
    atomadd r4, r4, 1                    #   of that core's node (recruit target with no reply, bit 27; the busy core is the NoC donor).
    bne r4, r14, NL_RET, false  # the clone slot is taken (an emergency claim): look again next window   AI [285] (Alex): hint true -> false (taken 0.0% of 102, Y36 6-18M)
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
#AI[381] switchctx 150                        # AI [378] (Alex): one sleep of 150 cycles replaces the chain of 3 switchctx
    switchctx 250                        # AI [381] (Alex): longer sleep for 1 lane. Y68 vs Y65: the [378] sleeps were shorter than the old chains took on a 1-lane core (each plain switchctx waited a round of the other contexts), so idle passes ran 81% more often (old 3-chain ~270 cycles)
    beq r15, r15, NL_PK_WAIT, true       # AI [378]: return / retry right after the sleep
    switchctx                            # AI [378]: unreachable filler (keeps every address unchanged)
    switchctx                            # AI [378]: unreachable filler (keeps every address unchanged)
NL_PK_READY:
    lhu_d r12, r11, 0                    # busy core id
#AI[364]    add r9, r9, 1023                     # free the entry for the next lap: seq = s + 1024
    add r9, r9, 4095                     # AI [364]: free the entry for the next lap: seq = s + 4096
    sh_d r9, r11, 2
    srl r11, r12, 15                     # AI [249]: bit 15 = a spawner-growth entry (its node has no backlog by design)
    and r12, r12, 0x1FFF
    setmembits r14                       # AI [278] (Alex): one outstanding post per core. The entry is consumed (taken or dropped):
    sll r9, r12, 2                       #   POSTED[poster] = 0 (stack 0, + core*4) so the poster may post again
    lw r13, POSTED_LOW
    add r9, r9, r13
    sw_d r14, r9, 0
    srl r13, r15, 4
    beq r12, r13, NL_PK_LOOP, false  # my own old entry: drop it and look again   AI [285] (Alex): hint true -> false (taken 0.0% of 42, Y36 6-18M)
    bne r11, r14, NL_PK_GO, false  # AI [249]: spawner-growth entry: no backlog check ([247] dropped them all: Y14 ramp)   AI [285] (Alex): hint true -> false (taken 0.0% of 42, Y36 6-18M)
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
    lw r10, NODE_ID_TABLE_LOW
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
CLONE_QUIET_CHECK:                       # AI [63]: link r13. r6 = 0 if no context holds a ray and the local queues are empty, else 1
    and r6, r6, 0
    add r6, r6, RAY_ARRAY
    add r8, r14, 16
CLONE_QUIET_LOOP:
    lbu r7, r6, 63
    bne r7, r14, CLONE_QUIET_BUSY, false
    add r6, r6, 64
    add r8, r8, -1
    bne r8, r14, CLONE_QUIET_LOOP, true
    add r6, r14, LOCAL_RAY_QUEUE
    lw r7, r6, 8
    bne r7, r14, CLONE_QUIET_BUSY, false
    lw r7, r6, 1044                      # AI [162]: receiver local queue too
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
# CLONE_REQUEST: busy side. Link r7. Uses r9-r14 only (r14 returns 0); restores membits to RAY_QUEUE_HIGH.
# AI [244] (Alex): busy tree. A busy core posts one entry for itself into its 16x16 region's busy ring; idle cores take
#   entries nearest-first (NL_PK_*). No probes, no replies. Rules: not parked, one posting context per core (REQ_ACTIVE),
#   per-core cooldown, rule 2 (4+ contexts stuck pushing: do not post), ring not nearly full, one outstanding post per core.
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
    bne r9, r14, CLONE_REQ_RET2, false   # another context of this core is recruiting
    getclk r12                           # AI [244] (Alex): busy tree. A busy core posts itself (one entry per post; every busy owner
    lw r11, CLONE_NEXT_REQ               #   may post) into its region's ring; idle cores take the entries (NL_PK_*). No probes, no NACKs,
    bgt r11, r12, CLONE_REQ_RET, false  # per-core cooldown not over yet   AI [285] (Alex): hint true -> false (taken 35.1% of 29033, Y36 6-18M)
    lw r11, PUSH_WAIT                    # AI [244] / [273] (Alex) rule 2: 4 or more of my contexts stuck pushing downstream: the bottleneck
                                         #   is that node, not mine, so do not post
    add r10, r14, 3                      # AI [273] (Alex): [272] reverted: 4 or more of my contexts stuck pushing: not busy
    bgt r11, r10, CLONE_REQ_RET, false  # AI [285] (Alex): hint true -> false (taken 0.9% of 18833, Y36 6-18M)
    lw r11, CLONE_REQ_COOLDOWN
    add r12, r12, r11
    sw r12, CLONE_NEXT_REQ
#AI[364]    jmp r13, MY_IDLE_LEAF                # r9 = my region's ring (uses r10-r12)
    jmp r13, NODE_RING                   # AI [364] (Alex): r9 = the busy ring on my node's home stack (its ray queue's stack; uses r10-r12)
    jmp r13, IDLE_LEAF_ADDR              # membits + r10 = ring base
    lw_d r11, r10, 8
#AI[364]    add r12, r14, 768
    add r12, r14, 3072                   # AI [364]: rings 4x bigger (4096 entries)
    bgt r11, r12, CLONE_REQ_RET, false  # ring nearly full (nobody is taking entries): skip   AI [285] (Alex): hint true -> false (taken 0.0% of 18668, Y36 6-18M)
    setmembits r14                       # AI [278] (Alex): one outstanding post per core: POSTED[me] (stack 0, + core*4)
    srl r9, r15, 4
    sll r9, r9, 2
    lw r10, POSTED_LOW
    add r9, r9, r10
    lw_d r10, r9, 0
    bne r10, r14, CLONE_REQ_RET, false  # an entry of mine is still on a ring: no post   AI [285] (Alex): hint true -> false (taken 0.0% of 18668, Y36 6-18M)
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
#AI[381] switchctx 150                        # AI [378] (Alex): one sleep of 150 cycles replaces the chain of 3 switchctx
    switchctx 250                        # AI [381] (Alex): longer sleep for 1 lane. Y68 vs Y65: the [378] sleeps were shorter than the old chains took on a 1-lane core (each plain switchctx waited a round of the other contexts), so idle passes ran 81% more often (old 3-chain ~270 cycles)
    beq r15, r15, CR_POST_WAIT, true     # AI [378]: return / retry right after the sleep
    switchctx                            # AI [378]: unreachable filler (keeps every address unchanged)
    switchctx                            # AI [378]: unreachable filler (keeps every address unchanged)
CR_POST_MINE:
    add r12, r12, 1
    sll r12, r12, 16
    srl r9, r15, 4
    lw r13, POST_GROW                    # AI [249] (Alex): spawner-growth post: entry bit 15 set (core ids < 8192)
    sll r13, r13, 15
    or r9, r9, r13
    or r12, r12, r9
    sw_d r12, r11, 0                     # slot = core | (s + 1) << 16
    sw r14, POST_GROW                    # AI [249]: consumed
    add r9, r10, 8
    atomadd_d r12, r9, 1                 # count++
CLONE_REQ_RET:
    and r14, r14, 0
    sw r14, REQ_ACTIVE
CLONE_REQ_RET2:
    lw r9, RAY_QUEUE_HIGH
    setmembits r9
    and r14, r14, 0
    jmp r15, r7
#AI[197]     srl r9, r15, 4                       #   membits set. Uses r9-r12. Stack = 4*(y >> 5) + (x >> 5) as in IDLE_LEAF_ADDR:
#AI[197]     and r10, r9, 127                     #   high = stack >> 1, bit 31 = stack & 1. Core id = y * 128 + x.
#AI[197]     srl r10, r10, 5                      # sx = x >> 5 (0-3)
#AI[197]     srl r9, r9, 12                       # sy = y >> 5 (0-1)
#AI[197]     sll r9, r9, 1
#AI[197]     srl r11, r10, 1
#AI[197]     or r9, r9, r11                       # high = 2 * sy + (sx >> 1)
#AI[197]     setmembits r9
#AI[197]     and r10, r10, 1
#AI[197]     sll r10, r10, 31                     # bit 31 = sx & 1
#AI[197]     lw r11, BR_CNT_LOW
#AI[197]     or r10, r10, r11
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
    blte r9, r10, RNS_RET, false  # AI [285] (Alex): hint true -> false (taken 0.0% of 4, Y36 6-18M)
    sw r9, CLONE_WARMUP
RNS_RET:
    jmp r15, r13
EMERG_PUSH:                              # AI [162]: link r13. Put node r12 on the emergency queue; never fails (the caller holds its flag).
    lw r9, EMERGENCY_QUEUE_HIGH          #   r14 = 0. Uses r9-r11 and membits.
    setmembits r9
    lw r9, EMERGENCY_QUEUE_LOW
    add r10, r9, 4                       # AI [179]: seq ring (see the producer in the ray push): no reservation on count
    atomadd_d r11, r10, 4                # t = old tail
    srl r10, r11, 2                      # r10 = s = t / 4 mod 2^16
    sll r10, r10, 16
    srl r10, r10, 16
    and r11, r11, 0x7FFF
    add r11, r11, r9
    add r11, r11, 12
EMERG_PUSH_WAIT:
    lhu_d r9, r11, 2                     # seq (r9 is reloaded below)
    beq r9, r10, EMERG_PUSH_MINE, true
    jmp r9, RELAX3_R9                   # AI [179]: relax() = 3 switchctx (shared, saves SRAM: the image must end below the node table at 19968)
    beq r15, r15, EMERG_PUSH_WAIT, true
EMERG_PUSH_MINE:
    add r10, r10, 1                      # AI [179] (Alex): publish with a plain store of the whole entry: {q, seq = s + 1}
    sll r10, r10, 16
    sll r9, r12, 16                      # AI [179]: q to 16 bits. Callers pass `and r12, r7, 0xFFFF`, which is a no-op (the immediate
    srl r9, r9, 16                       #   sign-extends to -1), so r12 can carry the CLONE_TGT type bits 28-30; the old sh_d dropped them
    or r10, r10, r9
    sw_d r10, r11, 0                     # slot = q | (s + 1) << 16
    lw r9, EMERGENCY_QUEUE_LOW
    add r9, r9, 8
    atomadd_d r15, r9, 1                 # announce: count++
    jmp r15, r13
EMERG_CLAIM:                             # AI [211] (Alex): link r13. Claim one waiting emergency entry before draining: claims (stack 0,
    setmembits r14                       #   SWEEP_CURSOR_LOW + 8) may not exceed the queue count. r5 = 1 claimed (EMERG_CLAIM_HELD set), else 0.
    lw r6, EMERGENCY_QUEUE_LOW           #   Uses r5-r7, membits = 0 (stack 0). Was: every spawner with > 1 owner drained for the same
    lw_d r7, r6, 8                       #   entry (X10 37.2M: 5,834 of 6,259 branch cores mid-drain, ~78 entries waiting).
    lw r6, SWEEP_CURSOR_LOW
    add r6, r6, 8
    atomadd_d r5, r6, 1                  # old claims
    bgt r7, r5, EC_OK, false  # count > claims before mine: an entry is mine   AI [285] (Alex): hint true -> false (taken 0.0% of 927651, Y36 6-18M)
    atomadd_d r5, r6, -1                 # none left: undo
    and r5, r5, 0
    jmp r15, r13
EC_OK:
    add r5, r14, 1
    sw r5, EMERG_CLAIM_HELD
    jmp r15, r13
EMERG_UNCLAIM:                           # AI [211]: link r13. Drop my claim if I hold one. Uses r6 (and membits = 0 if it had one).
    lw r6, EMERG_CLAIM_HELD
    beq r6, r14, EU_RET, false  # AI [285] (Alex): hint true -> false (taken 43.9% of 214, Y36 6-18M)
    sw r14, EMERG_CLAIM_HELD
    setmembits r14
    lw r6, SWEEP_CURSOR_LOW
    add r6, r6, 8
    atomadd_d r15, r6, -1
EU_RET:
    jmp r15, r13




IRQ_CTX:                                 # AI [115]: dedicated interrupt context (15). Handlers return to the yield.
    intena 32
    intena 33
    intena 34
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
#AI[203] jmp r2, NL_TICK                      # AI [198] (Alex): node-load controller (was IDLE15_CHECK, [186b])
    jmp r2, NL_TICK                      # AI [198] (Alex): node-load controller; returns r3 = r14 = 0
IRQ_NL_SKIP:
    lw r7, CLONE_TGT                     # AI [162]: a recruit target (NACK) or a swept node (emergency queue) that context 0
    beq r7, r3, IRQ_CTX_LOOP, true       #   has not taken within IDLE_WINDOW is settled here
    srl r9, r7, 29
    beq r9, r3, IRQ_CTX_LOOP, true       #   (bit 28 targets belong to context 0)
    getclk r9
    lw r10, CLONE_TGT_TIME
    sub r9, r9, r10
    lw r10, NACK_TIMEOUT                 # AI [193] (Alex): untaken recruit target NACKed after 30K (was IDLE_WINDOW, 50K)
    bgt r10, r9, IRQ_CTX_LOOP, true
    add r9, r3, CLONE_TAKEN
    atomadd r9, r9, 1
    bne r9, r3, IRQ_CTX_LOOP, true       # context 0 took it
    srl r9, r7, 30
    beq r9, r3, IRQ_TO_PUSH, true
    jmp r13, RECRUIT_NACK_SEND
    beq r15, r15, IRQ_TO_CLR, true
IRQ_TO_PUSH:
    and r12, r7, 0xFFFF
    and r14, r14, 0
    jmp r13, EMERG_PUSH
IRQ_TO_CLR:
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
    beq r10, r14, NOC_RX_FAIL, false  # AI [285] (Alex): hint true -> false (taken 0.0% of 796, Y36 6-18M)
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
    beq r12, r11, NOC_RX_FAIL, false  # 2'. REFUSE (0xE0000002): the source left the node   AI [285] (Alex): hint true -> false (taken 0.0% of 725, Y36 6-18M)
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
    beq r9, r14, NOC_RX_OK, false  # AI [285] (Alex): hint true -> false (taken 11.1% of 7174, Y36 6-18M)
    block r10, r14
NOC_RX_WORD:
    block r11, r14
    sw r11, r9, 0
    add r9, r9, 4
    add r10, r10, -1
    bne r10, r14, NOC_RX_WORD, true
    beq r15, r15, NOC_RX_REGION, true
NOC_RX_OK:
    lw r12, NODE_ARRAY_HIGH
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
    bne r9, r14, NOC_GS_GOTGO, false  # AI [285] (Alex): hint true -> false (taken 6.0% of 13382, Y36 6-18M)
    nonblock r9, r6
    bne r9, r14, NOC_GS_GOTWORD, false  # AI [285] (Alex): hint true -> false (taken 0.0% of 12586, Y36 6-18M)
    beq r15, r15, NOC_GS_WAITGO, true    # AI [182]: keep waiting (BUSY to other requesters meanwhile)
NOC_GS_GOTWORD:
    block r9, r6
    srl r12, r9, 31
    bne r12, r14, NOC_GS_WAITGO, true    # AI [113]: stale bit-31 word on 34: drop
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
    bne r12, r7, NOC_GS_WAITGO, false  # not my clone (stale): keep waiting   AI [285] (Alex): hint true -> false (taken 0.0% of 797, Y36 6-18M)
    srl r12, r9, 29
    add r8, r14, 4
    beq r12, r8, NOC_GS_RET, false  # 3'. CANCEL (0x80000000 | id)   AI [285] (Alex): hint true -> false (taken 0.0% of 797, Y36 6-18M)
    add r8, r14, 6
    bne r12, r8, NOC_GS_WAITGO, false  # not a GO either: keep waiting   AI [285] (Alex): hint true -> false (taken 0.0% of 797, Y36 6-18M)
    sll r9, r7, 6                        # 3. GO (0xC0000000 | id): stream on the clone's pipe 0
NOC_GS_OK:
    add r10, r14, ROOT_NODE_ADDRESS
    add r11, r14, 1
    jmp r12, NOC_SEND_REGION
    add r10, r14, ROOT_NODE_ID
    add r11, r14, 1
    jmp r12, NOC_SEND_REGION
    add r10, r14, SRAM_NODE_ALLOC_PTR
    add r11, r14, 1
    jmp r12, NOC_SEND_REGION
    add r10, r14, LEAF_CORE_LOOKUP_TABLE
    add r11, r14, 65
    jmp r12, NOC_SEND_REGION
    add r10, r14, INDEX_ARRAY_BASE       # AI [B1]: spine geometry pointers: INDEX_ARRAY_BASE, VERTEX_ARRAY_BASE, BR_GEO_END
    add r11, r14, 1
    jmp r12, NOC_SEND_REGION
    add r10, r14, VERTEX_ARRAY_BASE
    add r11, r14, 1
    jmp r12, NOC_SEND_REGION
    add r10, r14, BR_GEO_END
    add r11, r14, 1
    jmp r12, NOC_SEND_REGION
    lw r10, BRANCH_START_OF_GEO          # node array + spine geometry: [base, BR_GEO_END)  AI [B1]: was [base, alloc pointer)
    lw r11, BR_GEO_END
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
    bne r7, r14, NOC_SR_WORD, false  # stale GO/CANCEL: drop   AI [285] (Alex): hint true -> false (taken 0.0% of 725, Y36 6-18M)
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
    sw r10, SPAWNED_RAY_POOL_HIGH        # AI [263] (Alex): my pool = my stack pair (stacks 0-1 -> pool 0 on stack 1, 2-3 -> pool 1 on stack 3, ...)
    lw r11, DIV_TABLE_LOW
    or r11, r11, r9
    sw r11, DIV_TABLE_LOW
    sw r10, INV_SQRT_TABLE_HIGH
    lw r11, INV_SQRT_TABLE_LOW
    or r11, r11, r9
    sw r11, INV_SQRT_TABLE_LOW
    sw r10, INT_TO_FLOAT_TABLE_HIGH
    lw r11, INT_TO_FLOAT_TABLE_LOW
    or r11, r11, r9
    sw r11, INT_TO_FLOAT_TABLE_LOW
    jmp r13, NOC_GEO_RECEIVE             # AI [102]: returns only when the geometry must come from DRAM (DFS below)
    # NOTE:
    # The current C snippet has two real problems:
    #   1) the root push in the C is inconsistent with the stack growth direction
    #   2) the recurse logic has an unconditional goto that makes the owner checks bogus
    # This assembly follows the intended behavior, not those broken lines literally.

    and r14, r14, 0                          # r14 = 0

    # set_address_bits(self.node_array_high);
    lw r12, NODE_ARRAY_HIGH
    setmembits r11, r12                      # r11 = old membits (ignored), membits = node_array_high

    # stack_top = DFS_STACK;
    add r2, r14, DFS_STACK                   # r2 = stack_top

    # -- push root onto stack --
    sw r14, r2, 0                            # dram_idx = 0
    add r11, r14, 0xFFFF
    sh r11, r2, 4                            # parent_ptr = 0xFFFF (null sentinel)
    sh r14, r2, 6                            # patch_left = 0
    sh r14, r2, 8                            # patch_right = 0
    sh r14, r2, 10                           # is_right = 0
    sw r14, r2, 12                           # depth = 0
    add r2, r2, 16                           # stack_top++

    # leaf_node_table_ptr = self.leaf_core_lookup_table;
    add r3, r14, LEAF_CORE_LOOKUP_TABLE      # r3 = leaf_node_table_ptr

dfs_loop:
    # if (stack_top == DFS_STACK) goto dfs_done;
    and r14, r14, 0
    add r11, r14, DFS_STACK
    beq r2, r11, BR_SPINE_GEO_COPY, true    # AI [B1]: was dfs_done; copy the spine triangles first

    add r2, r2, -16
    lw r4, r2, 0                             # dram_idx
    lhu r5, r2, 4                            # parent_ptr
    lhu r6, r2, 6                            # patch_left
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
    lbu_d r10, r12, 24                       # AI [B1]: tri_count (low byte of DRAM word 6) -> SRAM byte 31, as the leaf DFS does
    sb r10, r13, 31                          #   (0 for internal nodes and stubs; > 0 only for BVH leaves absorbed into the spine)
    lhu_d r10, r12, 32                       # AI [B1]: tri_start = byte offset of its first record in the spine index list
    sh r10, r13, 32

    # -- copy metadata --
    or r10, r10, 0xFFFF
    sh r10, r13, 34                          # core_owner
    lhu_d r10, r12, 40
    sh r10, r13, 40                          # queue_high_bit_addr
    lw_d r10, r12, 36
    sw r10, r13, 36                          # queue_low_bit_addr
    lw_d r10, r12, 44
    sw r10, r13, 44                          # node_id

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
    and r1, r1, 0                            # AI [288] (Alex): r1 = 1 if this node's queue is mine: low 32 bits AND high bits (+40) equal.
    lw r10, r13, 36                          #   Queue addresses are 33 bits; the low-only compare matched other stacks' queues (1/3, 5/7,
    bne r10, r11, DFS_MINE_DONE, true        #   0/2, 4/6). In Y38 branches 794794, 919274, 1076474 and 1113740 took another branch root as
    lhu r10, r13, 40                         #   their own (ROOT_NODE_ID / ROOT_NODE_ADDRESS), and 13 leaf nodes under them never got a hit
    lw r7, RAY_QUEUE_HIGH                    #   (the hole in the chair). r1 and r7 are free in this loop (r7 is set at CHECK_RECURSE).
    bne r10, r7, DFS_MINE_DONE, false
    add r1, r1, 1
DFS_MINE_DONE:

    # if (core_owner != 0xFFFF && core_owner != self.core_id) leaf_node_table_ptr[0] = node;
    lw r10, r13, 36                         # r10 = core_owner
#AI[288]    beq r10, r11, SKIP_LEAF_TABLE_INSERT, true
    bne r1, r14, SKIP_LEAF_TABLE_INSERT, false   # AI [288]: mine (33-bit match); r14 = 0 here
    or r14, r14, 0xFFFF
    beq r10, r14, SKIP_LEAF_TABLE_INSERT, true
    and r14, r14, 0
    add r14, r14, LEAF_CORE_LOOKUP_TABLE     # AI fix [48]: bound the table at 128 entries. The DFS also visits the unowned spine, whose 173 stubs
    add r14, r14, 256                        #   (one per branch) plus the treelet's own stubs overflowed the 130-entry table into
    blte r14, r3, SKIP_LEAF_TABLE_INSERT, false  #   LOCAL_RAY_QUEUE (header + slots). Only entry 128 (own root, set after the DFS) is still read.
    and r14, r14, 0
    sh r13, r3, 0
    add r3, r3, 2
SKIP_LEAF_TABLE_INSERT:
    and r14, r14, 0
    # if (parent_ptr != 0xFFFF) patch parent child pointer
    or r14, r14, 0xFFFF
    srl r14, r14, 16                         # AI fix [99]: the immediate sign-extends to 0xFFFFFFFF, never equal to the lhu parent_ptr 0xFFFF,
                                             #   so the root was "patched" through patch_left = 0: SRAM word 0 (reboot entry) = 16704. The next
                                             #   reboot of that core hit an invalid opcode (run 67 crash; run 68 BOOT_CLOBBER at this sh).
    beq r5, r14, SKIP_PATCH, true
    sh r13, r6, 0                            # *patch_left = node
SKIP_PATCH:
    and r14, r14, 0
    # if (owner == self->core_id) self->root_node = node;
    lw r10, r13, 36                         # owner = dram_node->core_owner
#AI[288]    bne r10, r11, CHECK_RECURSE, true
    beq r1, r14, CHECK_RECURSE, true         # AI [288]: not mine (33-bit match); r14 = 0 here
    lw r14, r13, 44                          # node_id
    sw r13, ROOT_NODE_ADDRESS
    and r14, r14, 0
CHECK_RECURSE:
    and r14, r14, 0                          # AI [B1]: a BVH leaf (tri_count != 0) has no children: copied, not recursed
    lbu r7, r13, 31
    bne r7, r14, dfs_loop, false

    # recurse if owner == 0xFFFF || owner == self->core_id
    or r14, r14, 0xFFFF
    beq r10, r14, DO_RECURSE, true
#AI[288]    lw r14, RAY_QUEUE_LOW
#AI[288]    beq r10, r14, SET_NODE_ID, true
    and r14, r14, 0                          # AI [288]: mine (33-bit match, r1 from DFS_MINE_DONE)
    bne r1, r14, SET_NODE_ID, false
    beq r15, r15, dfs_loop, true             # foreign owner: stop here
SET_NODE_ID:
    lw r10, r13, 44                        # node_id
    sw r10, ROOT_NODE_ID
DO_RECURSE:
    # -- push right child first (so left is processed first) --
    and r14, r14, 0
    lw_d r11, r12, 24                        # left_index
    srl r11, r11, 8
    add r10, r11, 1                        # right_idx

    add r12, r9, 1                           # child_depth = depth + 1

    sw r10, r2, 0                            # right_idx
    sh r13, r2, 4                            # parent = node

    add r10, r13, 26
    sh r10, r2, 6                            # patch_right = &node->right_child
    add r10, r14, 1
    sh r10, r2, 10                           # is_right = 1
    sw r12, r2, 12                           # depth + 1
    add r2, r2, 16

    # -- push left child --
    sw r11, r2, 0                            # left_idx
    sh r13, r2, 4
    add r10, r13, 24
    sh r10, r2, 6                            # patch_left = &node->left_child
    sh r14, r2, 10                           # is_right = 0
    sw r12, r2, 12
    add r2, r2, 16

    beq r15, r15, dfs_loop, true

BR_SPINE_GEO_COPY:                          # AI [B1]: spine triangles (BVH leaves absorbed into the shared spine). DRAM at
    and r14, r14, 0                          #   SPINE_GEO_HIGH/LOW: {index bytes, vertex bytes, index records (12 B), vertices
    lw r12, SPINE_GEO_HIGH                   #   (12 B)}, padded to 16 B. Copied right after the nodes; same record format and
    setmembits r12                           #   INDEX_ARRAY_BASE / VERTEX_ARRAY_BASE use as the leaf firmware.
    lw r1, SPINE_GEO_LOW
    lw_d r3, r1, 0                           # r3 = index bytes
    lw_d r4, r1, 4                           # r4 = vertex bytes
    add r1, r1, 8
    lw r6, SRAM_NODE_ALLOC_PTR
    sw r6, INDEX_ARRAY_BASE
    add r5, r6, r3
    sw r5, VERTEX_ARRAY_BASE
    add r5, r5, r4                           # r5 = end of the copy
    sw r5, BR_GEO_END
BR_GEO_COPY_LOOP:                            # 4 words per pass: the four loads are in flight together
    blte r5, r6, BR_GEO_COPY_DONE, false
    lw_d r7, r1, 0
    lw_d r8, r1, 4
    lw_d r9, r1, 8
    lw_d r10, r1, 12
    sw r7, r6, 0
    sw r8, r6, 4
    sw r9, r6, 8
    sw r10, r6, 12
    add r1, r1, 16
    add r6, r6, 16
    beq r15, r15, BR_GEO_COPY_LOOP, true
BR_GEO_COPY_DONE:
    lw r12, NODE_ARRAY_HIGH                  # membits as after the DFS / NoC receive
    setmembits r12
dfs_done:
    # *(self.leaf_core_lookup_table + 256) = self->root_node;
    lw r10, JUMP_TO_RAY_EAT_INTERRUPT
#AI[295]sw r10, 65408
    sw r10, 57216                        # AI [295]: 56 KB SRAM: top-of-SRAM slot moved down 8192 (was 65408)
#AI[295]sw r10, 65412
    sw r10, 57220                        # AI [295]: 56 KB SRAM: top-of-SRAM slot moved down 8192 (was 65412)
    lw r10, JUMP_TO_SWITCH_ROLES_INTERRUPT
#AI[295]sw r10, 65416
    sw r10, 57224                        # AI [295]: 56 KB SRAM: top-of-SRAM slot moved down 8192 (was 65416)
    and r14, r14, 0                         # r14 = 0
    lw r10, ROOT_NODE_ADDRESS               # r10 = ROOT_NODE_ADDRESS
    add r11, r14, LEAF_CORE_LOOKUP_TABLE    # r11 = leaf_core_lookup_table + 0
    add r11, r11, 256                       # r11 = leaf_core_lookup_table + 256
    sh r10, r11, 0                          # leaf_core_lookup_table + 256 = ROOT_NODE_ADDRESS
    
    add r1, r14, LOCAL_RAY_QUEUE
    sw r14, r1, 0
    sw r14, r1, 4
    sw r14, r1, 8
    add r1, r1, 12
    add r2, r14, 16
queue_loop_1:
    beq r2, r14, queue_loop_1_done, false  # AI [285] (Alex): hint true -> false (taken 5.9% of 13566, Y36 6-18M)
    sw r14, r1, 44   # AI [270]: slot state = 0 (free); was sb r14, r1, 63
    add r1, r1, 64
    add r2, r2, -1
    beq r15, r15, queue_loop_1, true

queue_loop_1_done:
    sw r14, r1, 0
    sw r14, r1, 4
    sw r14, r1, 8

    add r1, r1, 12

    add r2, r14, 16
queue_loop_2:
    beq r2, r14, queue_loop_2_done, false  # AI [285] (Alex): hint true -> false (taken 5.9% of 13566, Y36 6-18M)
    sw r14, r1, 44   # AI [270]: slot state = 0 (free); was sb r14, r1, 63
    add r1, r1, 64
    add r2, r2, -1
    beq r15, r15, queue_loop_2, true

queue_loop_2_done:
    add r1, r14, LOCAL_RAY_QUEUE         # AI fix [148]: zero both queues' `used` slot counters ([124]: even at +2072, receiver at
    add r1, r1, 2072                     #   +1036+2072). Only head/tail/count were cleared, and this SRAM is not downloaded, so a
    sw r14, r1, 0                        #   clone rebooted from a leaf kept leaf data there (LQAUDIT, run 113: used = +-2e9). Negative:
    add r1, r1, 1036                     #   the `old_used < 16` check always passes, count runs past the 16 slots and new rays
    sw r14, r1, 0                        #   overwrite unread ones (lost rays). Positive: the queue rejects every ray forever.
    sw r14, DONE_POLL_CNT                # AI fix [170] (Alex): these per-core words sit below the DO-NOT-INCLUDE line (not downloaded)
    sw r14, EAT_GATE_32                  # AI [388]: mailbox gates (not downloaded)
    sw r14, EAT_GATE_33
    sw r14, CLONE_NEXT_REQ               #   and nothing wrote them before their first read, so a clone rebooted from another role kept
    sw r14, REJ_T2                  #   that role's data there. A large leftover in CLONE_NEXT_REQ is a cooldown that never expires:
    sw r14, REJ_T1                      #   the core never asks for owners again.

    # *(self.local_queue_flushing) = 0;
    sw r14, LOCAL_QUEUE_FLUSHING

    # *(self.tile_data_sram + 4) = 0;
    add r1, r14, TILE_DATA_COUNT
    sw r14, r1, 4





    # *(self.core_handled->previously_idle) = 0;
    sw r14, PREVIOUSLY_IDLE




    # *(local_queue_flushing) = 0;
    sw r14, LOCAL_QUEUE_FLUSHING
#AI[295]lw r10, 65520                        # AI [61]: clone reboot? (flag from initialize_core) -> register as an owner now
    lw r10, 57328                        # AI [295]: 56 KB SRAM: top-of-SRAM slot moved down 8192 (was 65520)
    and r14, r14, 0
    bne r10, r14, HOME_REC_DONE, false   # AI [293] (Alex): first boot: SRAM 65528 (unused interrupt-vector slot of pipe 62) = my home
    lw r10, ROOT_NODE_ID                 #   queue q, bit 15 = a branch node. The bootloader never writes it, so it survives
    or r10, r10, 0x8000                  #   every later reboot (read by the [293] end-of-frame reboot).
#AI[295]sw r10, 65528
    sw r10, 57336                        # AI [295]: 56 KB SRAM: top-of-SRAM slot moved down 8192 (was 65528)
    and r10, r10, 0                      # r10 = 0 again: first boot
HOME_REC_DONE:
    beq r10, r14, CLONE_REG_INIT, false  # AI [198b]: first boot counts itself below; a clone reboot already counted itself in CLONE_COPY_LOAD   AI [285] (Alex): hint true -> false (taken 0.0% of 798, Y36 6-18M)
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
    bgt r14, r7, CLONE_REG_BACKOFF, false  # off WITHOUT touching it. Y13: ~2,500 joiners doing +1/-1 kept the word at -8192 + ~1,200,   AI [285] (Alex): hint true -> false (taken 0.0% of 798, Y36 6-18M)
                                         #   so the leaver waiting for exactly -8192 never got it (6338 frozen from <4M to 10.8M, ~4,150 cores).
    atomadd_d r7, r4, 1                  #   join and leave was serialized. A join now holds the lock word SHARED (+1, like the old readers);
    blte r14, r7, CLONE_REG_IN, true     #   a leaver still takes the ticket and the exclusive -8192 and waits for joiners to drain, so the
    atomadd_d r7, r4, -1                 #   leave swap never races a join. old < 0: a leaver holds it: back off and retry.
CLONE_REG_BACKOFF:
#AI[381] switchctx 150                        # AI [378] (Alex): one sleep of 150 cycles replaces the chain of 3 switchctx
    switchctx 250                        # AI [381] (Alex): longer sleep for 1 lane. Y68 vs Y65: the [378] sleeps were shorter than the old chains took on a 1-lane core (each plain switchctx waited a round of the other contexts), so idle passes ran 81% more often (old 3-chain ~270 cycles)
    beq r15, r15, CLONE_REG_JOIN, true   # AI [378]: return / retry right after the sleep
    switchctx                            # AI [378]: unreachable filler (keeps every address unchanged)
    switchctx                            # AI [378]: unreachable filler (keeps every address unchanged)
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
#AI[244f]     add r4, r3, 20
#AI[244f]     atomadd_d r7, r4, 8192               # release the writer lock
#AI[244f]     add r4, r3, 16
#AI[244f]     atomadd_d r7, r4, 1                  # now_serving++
    add r4, r3, 20
    atomadd_d r7, r4, -1                 # AI [244f]: drop my shared hold (no ticket was taken, so now_serving stays)
CLONE_REG_DONE:
    beq r15, r15, CLONE_REG_CNTED, true  # AI [198b] (Alex): a clone reboot was counted before the reboot (CLONE_COPY_LOAD)
CLONE_REG_INIT:
#AI[287]jmp r13, BR_CNT_ADDR                 # AI [189]: booted as a branch core: my stack's branch count++ (AI [198b]: first boot only)
#AI[287]atomadd_d r11, r10, 1
                                         # AI [287]: no branch count
CLONE_REG_CNTED:
    lw r9, RAY_QUEUE_HIGH
    setmembits r9
    intena 32
    intena 33
    intena 34
    setctx 16
    relinquish true
    and r14, r14, 0                      # AI [115] (Alex): context 15 is a dedicated interrupt context: it only yields, so every
    and r2, r15, 0xF                     #   request on pipes 32/33/34 is answered within a round of context switches, even when all
    xor r2, r2, 15                       #   workers spin without yielding (run 84 stall). Workers keep 32/33 as before.
    beq r2, r14, IRQ_CTX, false
    intdis 34                            # AI [115]: clone requests (34) are served by context 15 only (context 0 enabled it above)
    intena 32                            # AI [362] (Alex): every worker takes NoC ray deliveries (pipe 32) from the start. Enables are per
                                         #   context and `relinquish true` copies only the PC, so contexts 1-14 had none until their first
                                         #   SEND_RAY_LOOP (and odd ones then got 33, which senders do not use)
    and r14, r14, 0
    # ray_base = self.ray_array_base;
    add r1, r14, RAY_ARRAY
    and r2, r15, 0xF
    # ray_array_index = self.thread_id << 6;
    sll r2, r2, 6

    # ray = ray_base + index
    add r0, r1, r2
    sb r14, r0, 63 
    add r1, r14, LEAF_CORE_LOOKUP_TABLE
    lhu r1, r1, 256
    beq r15, r15, ray_done, true





JUMP_TO_RAY_EAT_INTERRUPT:
jmp r15, EAT_RAY_INTERRUPT
JUMP_TO_SWITCH_ROLES_INTERRUPT:
jmp r15, NOC_GEO_SEND_INTERRUPT  # AI [102]
NODE_ID_TABLE_LOW:
.data 63070000
SRAM_NODE_ALLOC_PTR:     
.data 20480          # AI [292]: node base 0x5000 (+256 B for the [292]/[293] code; was 20224 = 0x4F00)
BRANCH_START_OF_GEO:     
.data 20480          # AI [292]: node base 0x5000 (+256 B for the [292]/[293] code; was 20224 = 0x4F00)
HALF:                    
.data 0x3F000000
TWO:                     
.data 0x40000000
NEG_MAX:                 
.data 0x80000000
LIGHT_INTENSITY:                         # AI [292]: as leaf [205] (1.0, scales every light)
.data 0x3F800000
ONE_POINT_FIVE:          
.data 0x3FC00000
RANDOM_FLOAT_AND_MASK:    
.data 0x3FFFFFFF
RANDOM_TABLE_MASK:       
.data 0x0003FFF0
ONE:                    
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
SHADOW_EPS:                              # AI [207] (Alex): 0.1, raytracer.cu SHADOW_EPS (shadow/bounce origin offset along N)
.data 0x3DCCCCCD
NEG_ONE:                
.data 0xBF800000
INFINITY:               
.data 0x7F800000
SPAWNED_RAY_POOL_MASK:  
.data 0x00FFFFFF                         # AI [179]: 16 MB = 262144 x 64-byte slots (was 8 MB of 32-byte slots)
LOCAL_QUEUE_FLUSHING:   
.data 0
EMERGENCY_QUEUE_HIGH: 
.data 0
EMERGENCY_QUEUE_LOW: 
.data 62000000
SPAWNED_RAY_POOL_HIGH: 
.data 2                                  # AI [161] (Alex): pool on stack 5 (was stack 1: high 0, low 2250000000)
SPAWNED_RAY_POOL_LOW: 
.data 3667483648                         # AI [263] (Alex): 4 pools, one per stack pair, on stacks 1, 3, 5, 7 at bit 31 + 1_520_000_000
                                         #   (1_500_000_000 holds RAYS_COMPLETED on stack 7 and the tile queue on stack 6). The core's own
                                         #   pool is set at boot: SPAWNED_RAY_POOL_HIGH = my stack >> 1 (download_bvh_tree).
SLOT_IDX_HIGH:                           # AI [267] (Alex): SLOT_IDX[core] table: u32 per core, stack 4 at 1_540_000_000
.data 2
SLOT_IDX_LOW:
.data 1540000000
TILE_QUEUE_HIGH: 
.data 3                                  # AI [161] (Alex): tile queue on stack 6 (was stack 0, low 62001000)
TILE_QUEUE_LOW: 
.data 1500000000                         # AI [161]
PIXEL_DONE_HIGH:
.data 0
PIXEL_DONE_LOW:
.data 168000004
RAY_RESULT_HIGH: 
.data 0
RAY_RESULT_LOW: 
.data 170000000
RAYS_COMPLETED_HIGH: 
.data 3                                  # AI [161] (Alex): RAYS_COMPLETED on stack 7 (was stack 0, low 168000000)
RAYS_COMPLETED_LOW: 
.data 3647483648                         # AI [161]: bit 31 + 1_500_000_000
RAYS_IN_FLIGHT_HIGH:                     # AI [163] (Alex): was RAYS_ENTERED (same word). AI [B4]: stack 2 (membits 1, low < 2^31)
.data 1
RAYS_IN_FLIGHT_LOW:                      # AI [163]: rays in flight (+1 primary, +3/+2 per hit, -1 per finished ray). AI [74]: was rays that started a traversal (primary + pooled). AI [B4]: stack 2, 50_000_016 (was stack 0 168000016)
.data 50000016
INFLIGHT_CAP:                            # AI [74]: max rays in flight before tile spawning pauses
#AI[394].data 1000000000     # AI [261] (Alex): in-flight cap removed (1e9, as [189]); spawner growth no longer reads it ([259])
.data 150000         # AI [394] (Alex 18:21 CT Nov 28: "add a rays in flight cap of 150k"): spawners (tile and pooled rays) pause while RAYS_IN_FLIGHT > 150K
BR_CNT_LOW:                              # AI [189]: per-stack branch-core counter, low address on each stack (free: idle tree ends 1,600,262,144)
.data 1700000000
FRAME_BUF_HIGH: 
.data 0
FRAME_BUF_LOW: 
.data 200000
NODE_ARRAY_HIGH: 
.data 0
NODE_ARRAY_LOW: 
.data 2147483648
TRIANGLE_ARRAY_HIGH: 
.data 0
TRIANGLE_ARRAY_LOW: 
.data 100000000
INT_TO_FLOAT_TABLE_HIGH: 
.data 0
INT_TO_FLOAT_TABLE_LOW: 
.data 2000100000                # AI [152]: per-stack copy (was 150000 on stack 0); bit 31 set at boot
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
.data 150000   # AI [239] (Alex): drain/flush and untaken-recruit-target timeout 120K -> 150K
EMERG_MIN_RAYS:                          # AI [95]: an ownerless queue goes on the emergency queue above this many rays
.data 127                                # AI [162] (Alex): an ownerless queue goes on the emergency queue once it holds >= 128 rays (half full); smaller ones wait for the sweep
EMERG_FLAG_LOW:                          # AI [95]: per-queue on-emergency-queue flags, stack 0, + q*4
.data 63500000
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
POST_GROW:                               # AI [249]: 1 = the pending post (NL_WANT_REQ) is spawner growth
.data 0
PULL_T1:                                 # AI [231] (Alex, Y1): time of the full pull two before the last one (0 = none)
.data 0
PULL_T2:                                 # AI [231]: time of the last full pull
.data 0
FWD_CNT:                                 # AI [231]: forward requests received this decision window (EAT_RAY interrupts)
.data 0
SPAWN_CNT:                               # AI [231]: rays this core started (tile or pool) this decision window
.data 0
EMERG_CHK_NEXT:                          # AI [290]: next cycle this core's spawners may read the emergency queue count (word of DONE_CNT, unused since Y34)
.data 0
Y1_PULL_WIN:                             # AI [231]: 3 full pulls within this many cycles = busy
.data 50000
Y1_REJ_WIN:                              # AI [231]: 3 rejects within this many cycles = busy
.data 75000
NL_SAMPLE_INT:                           # AI [198] (Alex): cycles between samples
.data 50000          # AI [231] (Alex, Y1): one decision per 50K window (was 16384 x NL_DECIDE_N 4)
EMERG_POLL_NEXT:                         # AI [162]: next cycle a registered idle core looks at the emergency queue
.data 0
EMERG_POLL_WINDOW:                       # AI [162]
.data 5000
RECRUIT_ACK:                             # AI [162]: recruit reply on the requester's 16 + ctx; NACK = ACK + 1
.data 0xE0000011
RECRUIT_NACK:
.data 0xE0000012
IDLE_TREE_BASE:                          # AI [162]: idle-tree leaf queue q: stack (q bits) offset 1.6 GB + q * 8 KB: head(0) tail(4) count(8), slots {u16 core, u16 valid} from +20
.data 1600000000
EMERG_TEMPLATE_LOW:                      # AI [162]: per-queue boot template {q, is_branch<<31 | node}, stack 0, + q*8 (main.rs) (branch cores take emergency nodes now)
.data 63600000
EMERG_CLAIM_HELD:                        # AI [211]: 1 while this core holds an emergency claim (EMERG_CLAIM / EMERG_UNCLAIM)
.data 0
SWEEP_CURSOR_LOW:                        # AI [162]: stack 0: {cursor, node count (main.rs)} for the node-table sweep
.data 62040000
SWEEP_NEXT:                              # AI [162]: next cycle this core may sweep
.data 0
SWEEP_WINDOW:                            # AI [162]: cycles between sweeps of one core
.data 20000
CLONE_MY_SLOT:                        # cached core_slots index of this core (O(1) leave fast path)
.data 65535                               # AI [125]: 65535 = unknown (positive, so the index < owner_count check rejects it)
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
CLONE_MIN_OWNERS:                        # AI [72]: minimum owners a node keeps when a core donates itself
.data 1
RANDOM_TABLE_HIGH: 
.data 0
RANDOM_TABLE_LOW: 
.data 60000000
CAM_X: 
.data 0x440E4000
CAM_Y: 
.data 0x431F0000
CAM_Z: 
.data 0xC451C000
GRAB_FROM_TILE_ATOMADDER:
.data 0
# https://stackoverflow.com/questions/78072261/how-to-find-cameras-intrinsic-matrix-from-focal-length

CAM_CX:
.data 0x449FF000                     # AI [207] (Alex): 1279.5: fpix_x - CX = px + 0.5 - 1280, pixel centers as raytracer.cu
CAM_CY: 
.data 0x4433E000                     # AI [207] (Alex): 719.5: CY - fpix_y = 720 - (py + 0.5), pixel centers as raytracer.cu
CAM_INV_FOCAL: 
.data 0x3AB60B61                     # AI [206] (Alex): 1/720 -> vertical FOV 90 at 2560x1440, matches CUDA render framing (was 1/1280 = 90 deg horizontal)
# AI [338] (Claude): the tile struct below is addressed by OFFSET from TILE_DATA_COUNT (the tile start zeroes +16, +20, +24, +28,
#   +36; each context writes a byte at +16 + thread id), so every word here must stay in place even if nothing names it.
#   [325] removed TILE_INTER_INDEX_X/Y, RAYS_PROCESSED and LAST_OBSERVED_CYCLE from it, which moved PREVIOUSLY_IDLE to +28 and
#   LIGHT0_Y to +36 (Y44: corrupt idle flags and IDLE_CNT, light 0 moved); [338] put them back.
# AI [339] (Claude): the code's layout is the original one: +0 count, +4 is_active, +8 x, +12 y, +16..+31 cur_ray_spawned (16 bytes,
#   one per context), +32 rays_spawned (set to 1 at the tile start, +1 per spawned primary), +36 rays_forwarded (zeroed at the tile
#   start). [279] dropped one word of cur_ray_spawned, so since then +32 / +36 fell on RAYS_FORWARDED_OUT_FROM_TILE / RAYS_PROCESSED,
#   GRAB_FROM_TILE's RAYS_SPAWNED_FROM_TILE read the last cur_ray_spawned word (contexts 12-15's bytes) and contexts 12-15 wrote into
#   it. The fourth word is back; every offset again lands on the field it names. No behaviour change: rays_forwarded is never counted
#   (nothing increments +36), so GRAB_FROM_TILE spawns from the tile until it is exhausted either way.
TILE_DATA_COUNT: 
.data 0 #count
TILE_IS_ACTIVE: 
.data 0 
TILE_INTER_INDEX_X: 
.data 0 
TILE_INTER_INDEX_Y:
.data 0
TILE_CUR_RAY_SPAWNED:                    # AI [339]: cur_ray_spawned_from_tile[16] in bytes (4 words, as before [279])
.data 0 
.data 0 
.data 0 
.data 0
RAYS_SPAWNED_FROM_TILE: 
.data 0 #rays_spawned_from_tile
RAYS_FORWARDED_OUT_FROM_TILE: 
.data 0 #rays_forwarded_out_from_tile
RAYS_PROCESSED: 
.data 0
LAST_OBSERVED_CYCLE: 
.data 0
PREVIOUSLY_IDLE: 
.data 0
                                         # AI [164]: FLOAT_TO_BYTE_RGB_TABLE (128 words) removed: never filled, unused since [163]
LIGHT0_X: 
.data 0x44228000            # LIGHT0_X
LIGHT0_Y: 
.data 0x430C0000
LIGHT0_Z: 
.data 0xC42F0000
LIGHT0_R:                               # AI [292]: restored. SHADOW_RAY_MUST_BE_CALCULATED reads the colors as light_array[i] + 12/16/20
.data 0x3F800000
LIGHT0_G: 
.data 0x00000000
LIGHT0_B: 
.data 0x00000000
LIGHT1_X: 
.data 0x43FA0000
LIGHT1_Y: 
.data 0x430C0000
LIGHT1_Z: 
.data 0xC4480000
LIGHT1_R: 
.data 0x00000000
LIGHT1_G: 
.data 0x3F800000
LIGHT1_B: 
.data 0x00000000
LIGHT2_X: 
.data 0x444D0000
LIGHT2_Y: 
.data 0x430C0000
LIGHT2_Z: 
.data 0xC4160000
LIGHT2_R: 
.data 0x00000000
LIGHT2_G: 
.data 0x00000000
LIGHT2_B: 
.data 0x3F800000
SPINE_GEO_HIGH:                         # AI [B1]: DRAM spine geometry (stack 0), written by the simulator
.data 0
SPINE_GEO_LOW:
.data 66000000
ROOT_NODE_ADDRESS: 
.data 16384 # 0x000022C4
CAM_DX:
.data 0x3F211D9C
CAM_DY:
.data 0xBF11B30F
CAM_DZ:
.data 0x3F0780C3
CAM_RIGHT_X:
.data 0xBF24CB85                     # AI [206] (Alex): RIGHT negated = normalize(cross(F, worldUp)) like raytracer.cu; old image was mirrored
CAM_RIGHT_Y:
.data 0x00000000
CAM_RIGHT_Z:
.data 0x3F43E1FB                     # AI [206] (Alex): RIGHT negated
CAM_UP_X:
.data 0x3EDF0BC5
CAM_UP_Y:
.data 0x3F527375
CAM_UP_Z:
.data 0x3EBB9B7C            # DO NOT INCLUDE LINES BELOW THIS AS PULLED FROM DRAM 
RAY_ARRAY: 
.data(256) 0
LEAF_CORE_LOOKUP_TABLE: 
.data(65) 0                 # AI fix: was 64 words; entry 128 (root ptr, byte 256) overlapped LOCAL_RAY_QUEUE head
LOCAL_RAY_QUEUE: 
.data(778) 0                             # AI [162]: was 1048 words. Two 16-slot queues (+0, +1036) and their `used` counters (+2072, +3108) need 3112 bytes; frees 1080 bytes for code (image must end below the node base 0x4E00).
DFS_STACK: 
.data(256) 0
EAT_GATE_32:                             # AI [388] (Alex): mailbox 32 gate (0 = free; the old-value-0 atomadd wins)
.data 0
EAT_GATE_33:                             # AI [388]: mailbox 33 gate
.data 0
DONE_POLL_CNT:                           # AI [135]: idle passes since the last RAYS_COMPLETED poll
.data 0
CLONE_WARMUP_DONE:                       # AI [136c]: 1 once this core has seen 1000 completed rays (not downloaded: 0 at power-up)
.data 0
CLONE_NEXT_REQ:                          # AI [137]: cycle of this core's next allowed clone request (not downloaded: 0 at power-up)
.data 0
REJ_T2:                                  # AI [143] / [231] (Alex): time of this core's last NoC full-reject (0 = none; not downloaded)
.data 0
REJ_T1:                                  # AI [231] (Alex): time of the full-reject before REJ_T2 (0 = fewer than 2 so far; not downloaded)
.data 0
RAY_TRIANGLE_REG_SPILL:                  # AI [B1]: 64 B per context for BR_triangle_intersect (not downloaded)
.data(256) 0
INDEX_ARRAY_BASE:                        # AI [B1]: spine index list in SRAM, set by BR_SPINE_GEO_COPY or the NoC clone stream
.data 0
VERTEX_ARRAY_BASE:                       # AI [B1]: spine vertices in SRAM
.data 0
BR_GEO_END:                              # AI [B1]: end of nodes + spine geometry (what a NoC clone source streams)
.data 0
