	.att_syntax
	.file	"24-tag-proposal-131927.ll"
	.text
	.globl	use                             # -- Begin function use
	.prefalign	4, .Lfunc_end0, nop
	.type	use,@function
use:                                    # @use
	.cfi_startproc
# %bb.0:
	retq
.Lfunc_end0:
	.size	use, .Lfunc_end0-use
	.cfi_endproc
                                        # -- End function
	.globl	main                            # -- Begin function main
	.prefalign	4, .Lfunc_end1, nop
	.type	main,@function
main:                                   # @main
	.cfi_startproc
# %bb.0:                                # %entry
	pushq	%r14
	.cfi_def_cfa_offset 16
	pushq	%rbx
	.cfi_def_cfa_offset 24
	subq	$200, %rsp
	.cfi_def_cfa_offset 224
	.cfi_offset %rbx, -24
	.cfi_offset %r14, -16
	leaq	100(%rsp), %rbx
	movq	%rbx, %rdi
	callq	use@PLT
	movq	%rsp, %r14
	movq	%r14, %rdi
	callq	use@PLT
	movq	ga@GOTPCREL(%rip), %rax
	movq	%rbx, (%rax)
	movq	gp@GOTPCREL(%rip), %rax
	movq	%r14, (%rax)
	callq	observe@PLT
	addq	$200, %rsp
	.cfi_def_cfa_offset 24
	popq	%rbx
	.cfi_def_cfa_offset 16
	popq	%r14
	.cfi_def_cfa_offset 8
	retq
.Lfunc_end1:
	.size	main, .Lfunc_end1-main
	.cfi_endproc
                                        # -- End function
	.globl	observe                         # -- Begin function observe
	.prefalign	4, .Lfunc_end2, nop
	.type	observe,@function
observe:                                # @observe
	.cfi_startproc
# %bb.0:
	movq	ga@GOTPCREL(%rip), %rax
	movq	(%rax), %rcx
	movq	gp@GOTPCREL(%rip), %rdx
	xorl	%eax, %eax
	cmpq	(%rdx), %rcx
	sete	%al
	retq
.Lfunc_end2:
	.size	observe, .Lfunc_end2-observe
	.cfi_endproc
                                        # -- End function
	.type	ga,@object                      # @ga
	.bss
	.globl	ga
	.p2align	3, 0x0
ga:
	.quad	0                               # 0x0
	.size	ga, 8

	.type	gp,@object                      # @gp
	.globl	gp
	.p2align	3, 0x0
gp:
	.quad	0                               # 0x0
	.size	gp, 8

	.section	".note.GNU-stack","",@progbits
