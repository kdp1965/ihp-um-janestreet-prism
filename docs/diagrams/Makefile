#==============================================================================
# Rules to build test diagrams.
#==============================================================================
LOCAL         = 
FILES_TXT     = $(wildcard *.txt)
FILES_TXT_PNG = $(FILES_TXT:.txt=.png)
FILES_TXT_DARK = $(FILES_TXT:.txt=_dark.png)

FILES_OUT = $(FILES_TXT_PNG) $(FILES_TXT_DARK)
LOCAL_TARGET = $(wildcard $(TARGET))

THEME       ?= light

all: $(FILES_OUT)
	
%_dark.png: %.txt .asceerc
	$(LOCAL)ascee -t dark -o $@ $<

%.png: %.txt .asceerc
	$(LOCAL)ascee -t $(THEME) $<

clean:
	@rm -f $(FILES_OUT)

# vim:  ts=4 sw=4 noet


