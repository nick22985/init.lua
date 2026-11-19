; extends

; Stonecutter directives: //? if >=1.20.5 {   /*? if fabric {*/
(((line_comment) @keyword.directive
	(#lua-match? @keyword.directive "^//%?"))
	(#set! priority 110))

(((block_comment) @keyword.directive
	(#lua-match? @keyword.directive "^/%*%?"))
	(#set! priority 110))
