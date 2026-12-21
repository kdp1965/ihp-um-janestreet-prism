#==============================================================================
# Rules to build test diagrams.
#==============================================================================
LOCAL         = 
FILES_TXT     = $(wildcard *.txt)
FILES_TXT_PNG = $(FILES_TXT:.txt=.png)

FILES_OUT = $(FILES_TXT_PNG)
LOCAL_TARGET = $(wildcard $(TARGET))

THEME       ?= light

all: $(FILES_OUT)
	
%.png: %.txt .asceerc
	$(LOCAL)ascee -t $(THEME) $<

clean:
	@rm -f $(FILES_OUT)

# vim:  ts=4 sw=4 noet


