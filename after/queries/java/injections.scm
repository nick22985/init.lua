; extends

; Stonecutter: inactive version branches are commented out as /* ... */ right after
; a //? or /*? directive. Parse them as Java so they're not one flat comment.
((line_comment) @_directive
	.
	(block_comment) @injection.content
	(#lua-match? @_directive "^//%?")
	(#offset! @injection.content 0 2 0 -2)
	(#set! injection.language "java"))

((block_comment) @_directive
	.
	(block_comment) @injection.content
	(#lua-match? @_directive "^/%*%?")
	(#offset! @injection.content 0 2 0 -2)
	(#set! injection.language "java"))
