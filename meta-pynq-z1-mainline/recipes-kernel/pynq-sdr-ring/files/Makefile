obj-m := pynq-sdr-ring.o
pynq-sdr-ring-y := pynq_sdr_ring.o
ccflags-y := -Wall -Wextra -Werror=overflow -Wno-unused-parameter

SRC := $(shell pwd)

all:
	$(MAKE) -C $(KERNEL_SRC) M=$(SRC) modules

modules_install:
	$(MAKE) -C $(KERNEL_SRC) M=$(SRC) modules_install

clean:
	rm -f *.o *~ core .depend .*.cmd *.ko *.mod *.mod.c
	rm -f Module.markers Module.symvers modules.order
	rm -rf .tmp_versions Modules.symvers
