.org  40    # TODO Double check
.data 40        # TODO Double check

    # uint32_t dram_queue_array_address = self.dram_queue_array_low + (self.core_id << 3);
    beq r15, r15, INITIALIZE_CORE, true
    
    RAY_QUEUE_HIGH: 
    .data 0xA5A5A5A5
    RAY_QUEUE_LOW: 
    .data 0xDEADBEEF
    IS_BRANCH_CORE: 
    .data 0x69696969
    ROOT_NODE_ID:           
    .data 0x67676767
    NODE_INDEX_OF_ROOT:
    .data 0xCAFEBABE
INITIALIZE_CORE:
    lw r0, dram_queue_array_high    

    setmembits r0   
    srl r14, r15, 4
    sll r14, r14, 3

    # uint32_t upper_addr = self.dram_queue_array_high;
    lw r1, dram_queue_array_low      # r1 = upper_addr
    add r1, r1, r14

    # uint32_t dram_queue_high = load_dram_word(dram_queue_array_address);
    lw_d r2, r1, 0                       # r2 = node_id
    lw_d r3, r1, 4 #r3 = is_branch_core
    srl r4, r3, 31

    sw r2, ROOT_NODE_ID
    # uint32_t dram_queue_low = load_dram_word(dram_queue_array_address + 4);
    sw r4, IS_BRANCH_CORE
    lw r4, AND_MASK
    and r4, r4, r3
    sw r4, NODE_INDEX_OF_ROOT
    srl r5, r3, 30                       # AI [61]: boot-table bit 30 = this is a clone reboot (set by the donor)
    and r5, r5, 1
    sw r5, 57328                         # AI [295]: 56 KB SRAM: top-of-SRAM slot moved down 8192 (was 65520)
    lw r0, dram_queue_addresses_high    

    setmembits r0   
    sll r14, r2, 3

    # uint32_t upper_addr = self.dram_queue_array_high;
    lw r1, dram_queue_addresses_low      # r1 = upper_addr
    add r1, r1, r14

    # uint32_t dram_queue_high = load_dram_word(dram_queue_array_address);
    lw_d r2, r1, 0                       # r2 = RAY_QUEUE_HIGH
    lw_d r3, r1, 4                       # r3 = RAY_QUEUE_LOW
    sw r2, RAY_QUEUE_HIGH
    sw r3, RAY_QUEUE_LOW
    setmembits r2
    beq r15, r15, INIT_SKIP_REGISTER, true # AI [267] (Alex): never register here: main.rs writes the startup owner lists and SLOT_IDX; clones register in CLONE_REG (same size, so the init image layout is unchanged)
    add r3, r3, 12
    atomadd_d r4, r3, 1
MY_TICKET_HAS_NOT_ARRIVED:
    lw_d r5, r3, 4
    bne r4, r5, MY_TICKET_HAS_NOT_ARRIVED, true
    add r3, r3, 8
    atomadd_d r5, r3, -8192
    and r4, r4, 0
    add r4, r4, -8192
WAIT_FOR_WRITER_LOCK:
    lw_d r5, r3, 0
    bne r5, r4, WAIT_FOR_WRITER_LOCK, false
    add r3, r3, 4
    atomadd_d r4, r3, 1
    sll r4, r4, 1
    add r4, r3, r4
    srl r6, r15, 4
    sh_d r6, r4, 4
    add r3, r3, -4
    atomadd_d r15, r3, 8192
    add r3, r3, -4
    atomadd_d r15, r3, 1

INIT_SKIP_REGISTER:
    lw r4, IS_BRANCH_CORE
    and r0, r0, 0
    beq r4, r0, download_leaf_core_code, true

    # uint32_t r1 = self.num_instructions_branch;
    lw r1, num_instructions_branch

    # uint32_t r2 = self.branch_addr_low;
    lw r2, branch_addr_low

    # goto OWN_STACK_IMAGE;
    beq r15, r15, OWN_STACK_IMAGE, true   # AI [290]

    # uint32_t r1 = self.num_instructions_leaf;
download_leaf_core_code:
    lw r1, num_instructions_leaf     # r1 = num_instructions_leaf

    # uint32_t r2 = self.leaf_addr_low;
    lw r2, leaf_addr_low             # r2 = leaf_addr_low

OWN_STACK_IMAGE:                         # AI [290] (Alex): download the image from my own stack's copy (main.rs writes one into every stack
    srl r5, r15, 4                       #   at 2_001_000_000 / 2_001_100_000). Every reboot read it from stack 0, one word per load; at the
    srl r6, r5, 12                       #   end of Y38 stack 0's incoming link had ~29.5K far requests queued, ~740 cycles per word, ~1.8M
    sll r6, r6, 2                        #   cycles per boot. Stack = (core_id >> 12) * 4 + ((core_id >> 5) & 3), as [152].
    srl r5, r5, 5
    and r5, r5, 3
    or r5, r5, r6                        # my stack 0..7
    srl r6, r5, 1
    setmembits r6                        # membits = stack >> 1
    and r5, r5, 1
    sll r5, r5, 31
    or r2, r2, r5                        # address bit 31 = stack & 1
    # uint32_t r3 = self.start_of_code_in_sram;
bootloader_reuse:
    lw r3, START_OF_DOWNLOADING_MORE_CODE
    # goto bootloader_loop;
    beq r15, r15, 20, true   # unconditional jump to bootloader
    
dram_queue_array_low:
    .data 20000   
dram_queue_array_high:
    .data 0  
dram_queue_addresses_high:
    .data 0  
dram_queue_addresses_low:
    .data 63070000  
num_instructions_branch:
#AI[337]    .data 3360   # AI [325] (Claude): RAY_ARRAY 0x34C4: (0x34C4 - 0x44) / 4 = 3360 (unused and commented-out variables removed; image ends 0x4E0C, node base 0x5000)
#AI[338]    .data 3367   # AI [337] (Claude): RAY_ARRAY 0x34E0: (0x34E0 - 0x44) / 4 = 3367 (final pass on stack 0 cores only, +7; image ends 0x4E28, node base 0x5000)
#AI[339]    .data 3371   # AI [338] (Claude): RAY_ARRAY 0x34F0: (0x34F0 - 0x44) / 4 = 3371 (tile struct words restored, +4; image ends 0x4E38, node base 0x5000)
#AI[350]    .data 3372   # AI [339] (Claude): RAY_ARRAY 0x34F4: (0x34F4 - 0x44) / 4 = 3372 (4th cur_ray_spawned word back, +1; image ends 0x4E3C, node base 0x5000)
#AI[362]    .data 3375   # AI [350] (Claude): RAY_ARRAY 0x3500: (0x3500 - 0x44) / 4 = 3375 (spawner growth p = (100K - in flight) / 400K, +3; image ends 0x4E48, node base 0x5000)
#AI[363]    .data 3376   # AI [362] (Claude): RAY_ARRAY 0x3504: (0x3504 - 0x44) / 4 = 3376 (workers enable pipe 32 at start, +1; image ends 0x4E4C, node base 0x5000)
#AI[364]    .data 3373   # AI [363] (Claude): RAY_ARRAY 0x34F8: (0x34F8 - 0x44) / 4 = 3373 (Y43 growth rule back, -3; image ends 0x4E40, node base 0x5000)
#AI[366]    .data 3381   # AI [364] (Claude): RAY_ARRAY 0x3518: (0x3518 - 0x44) / 4 = 3381 (one busy ring per stack, posts on the node's home stack, 1/3 look past my own, +8; image ends 0x4E60, node base 0x5000)
#AI[367]    .data 3387   # AI [366] (Claude): RAY_ARRAY 0x3530: (0x3530 - 0x44) / 4 = 3387 (BR_CNT upkeep + growth below 2500 branch cores, +6; image ends 0x4E78, node base 0x5000)
#AI[388]    .data 3416   # AI [367] (Claude): RAY_ARRAY 0x35A4: (0x35A4 - 0x44) / 4 = 3416 (home-stack park at 1/4, nearest-first PK_ORDER table, +29; image ends 0x4EF0, node base 0x5000)
#AI[392]    .data 3427   # AI [388] (Claude): RAY_ARRAY 0x35D0: (0x35D0 - 0x44) / 4 = 3427 (mailbox gates on 32 / 33, +11; image ends 0x4F24, node base 0x5000)
    .data 3442   # AI [392] (Claude): RAY_ARRAY 0x360C: (0x360C - 0x44) / 4 = 3442 (Y75b + stale check and backlog tick count the receiver ring, +15; image ends 0x4F60, node base 0x5000)
branch_addr_high:
    .data 0   
branch_addr_low:
    .data 2001000024                     # AI [290]: + bit 31 / membits of my stack (OWN_STACK_IMAGE); was stack 0, 424
num_instructions_leaf:
#AI[333]    .data 2579   # AI [292] (Claude): leaf RAY_ARRAY 0x26E8: (0x26E8 - 0x44) / 4 + 106 = 2579 ([293] end-of-frame reboot, home record)
#AI[335]    .data 2567   # AI [333] (Claude): leaf RAY_ARRAY 0x26B8: (0x26B8 - 0x44) / 4 + 106 = 2567 (switchctx runs -> RELAX / RELAX_12 / RELAX_R8; image ends 0x3C74, NODE_ARRAY_TOP 0x4300)
#AI[337]    .data 2544   # AI [335] (Claude): leaf RAY_ARRAY 0x265C: (0x265C - 0x44) / 4 + 106 = 2544 (unused variables and their stores removed; image ends 0x3ADC, NODE_ARRAY_TOP 0x4300)
#AI[362]    .data 2551   # AI [337] (Claude): leaf RAY_ARRAY 0x2678: (0x2678 - 0x44) / 4 + 106 = 2551 (final pass on stack 0 cores only, +7; image ends 0x3AF8, NODE_ARRAY_TOP 0x4300)
#AI[364]    .data 2552   # AI [362] (Claude): leaf RAY_ARRAY 0x267C: (0x267C - 0x44) / 4 + 106 = 2552 (workers enable pipe 32 at start, +1; image ends 0x3AFC, NODE_ARRAY_TOP 0x4300)
#AI[366]    .data 2560   # AI [364] (Claude): leaf RAY_ARRAY 0x269C: (0x269C - 0x44) / 4 + 106 = 2560 (one busy ring per stack, posts on the node's home stack, 1/3 look past my own, +8)
#AI[367]    .data 2566   # AI [366] (Claude): leaf RAY_ARRAY 0x26B4: (0x26B4 - 0x44) / 4 + 106 = 2566 (BR_CNT upkeep, +6)
#AI[388]    .data 2595   # AI [367] (Claude): leaf RAY_ARRAY 0x2728: (0x2728 - 0x44) / 4 + 106 = 2595 (home-stack park at 1/4, nearest-first PK_ORDER table, +29)
#AI[392]    .data 2613   # AI [388] (Claude): leaf RAY_ARRAY 0x2770: (0x2770 - 0x44) / 4 + 106 = 2613 (mailbox gates on 32 / 33 / 36, +18)
    .data 2623   # AI [392] (Claude): leaf RAY_ARRAY 0x2798: (0x2798 - 0x44) / 4 + 106 = 2623 (Y75b + busy-post stale check counts a branch poster's receiver ring, +10)
leaf_addr_high:
    .data 0   
leaf_addr_low:
    .data 2001100024                     # AI [290]: + bit 31 / membits of my stack (OWN_STACK_IMAGE); was stack 0, 61010024
AND_MASK:
    .data 0x3FFFFFFF                    # AI [61]: was 0x7FFFFFFF; bit 30 is now the clone-boot flag
START_OF_DOWNLOADING_MORE_CODE:
    .data 0x44
