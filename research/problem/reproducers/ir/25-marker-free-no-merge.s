	.att_syntax
	.file	"25-marker-free-no-merge.ll"
	.text
	.globl	main                            # -- Begin function main
	.prefalign	4, .Lfunc_end0, nop
	.type	main,@function
main:                                   # @main
	.cfi_startproc
# %bb.0:                                # %entry
	pushq	%rbx
	.cfi_def_cfa_offset 16
	subq	$304, %rsp                      # imm = 0x130
	.cfi_def_cfa_offset 320
	.cfi_offset %rbx, -16
	movl	%edi, %ebx
	leaq	204(%rsp), %rdi
	callq	opaque@PLT
	testb	$1, %bl
	je	.LBB0_2
# %bb.1:                                # %left
	leaq	104(%rsp), %rdi
	jmp	.LBB0_3
.LBB0_2:                                # %right
	leaq	4(%rsp), %rdi
.LBB0_3:                                # %join
	callq	opaque@PLT
	xorl	%eax, %eax
	addq	$304, %rsp                      # imm = 0x130
	.cfi_def_cfa_offset 16
	popq	%rbx
	.cfi_def_cfa_offset 8
	retq
.Lfunc_end0:
	.size	main, .Lfunc_end0-main
	.cfi_endproc
                                        # -- End function
	.globl	opaque                          # -- Begin function opaque
	.prefalign	4, .Lfunc_end1, nop
	.type	opaque,@function
opaque:                                 # @opaque
	.cfi_startproc
# %bb.0:
	retq
.Lfunc_end1:
	.size	opaque, .Lfunc_end1-opaque
	.cfi_endproc
                                        # -- End function
	.section	".note.GNU-stack","",@progbits
