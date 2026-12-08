obj-m := pynq-axi-led.o pynq-fpga-ovl.o
pynq-axi-led-y := pynq_axi_led.o
pynq-fpga-ovl-y := pynq_fpga_ovl.o

SRC := $(shell pwd)

all:
	$(MAKE) -C $(KERNEL_SRC) M=$(SRC) modules

modules_install:
	$(MAKE) -C $(KERNEL_SRC) M=$(SRC) modules_install

clean:
	rm -f *.o *~ core .depend .*.cmd *.ko *.mod *.mod.c
	rm -f Module.markers Module.symvers modules.order
	rm -rf .tmp_versions Modules.symvers
