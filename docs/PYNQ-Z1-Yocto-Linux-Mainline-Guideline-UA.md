# PYNQ-Z1: власний відтворюваний дистрибутив Yocto з Linux 7.3.7, U-Boot SPL та OpenXC7

Інженерний посібник із побудови, апаратної перевірки та захисту вбудованої системи Zynq-7000

**Стан на 7 грудня 2026 року.** Окремий шар `meta-pynq-z1-mainline` визначає
дистрибутив `DISTRO = "pynq-z1-mainline"` (версія `1.0`) для плати Digilent
PYNQ-Z1 (`XC7Z020-1CLG400C`) і не потребує готових бінарних файлів PYNQ чи
пропрієтарних САПР. До складу входять завантажувачі `U-Boot SPL / U-Boot
2026.01` із генератором таблиць ініціалізації PS7 та 16-бітної DDR3-1066 за
рівняннями AMD UG585, підписаний RSA-2048 образ FIT, ядро `Linux 7.3.7` і
двослотовий механізм оновлень A/B із автоматичним відкатом. Конфігурація
програмованої логіки синтезується з коду Verilog відкритим набором інструментів
OpenXC7 безпосередньо під час збірки BitBake, завантажується через Device Tree
Overlays і керується платформовим драйвером ядра з підтримкою апаратних
переривань.

---

## 1. Постановка задачі, архітектура і межі застосовності

Стандартні дистрибутиви для плат Zynq-7000 зазвичай спираються на ланцюжок
заздалегідь зібраних компонентів: `zynq_fsbl.elf`, експортовані з Vivado
таблиці ініціалізації пам'яті, старі гілки ядра та готові файли `.bit`. Така
будова ускладнює тривалий супровід: оновлення ядра, перевірка безпеки або
чисте відтворення образу на новій робочій станції впираються у відсутність
прозорих вихідних кодів раннього старту й конфігурації ПЛІС.

Мета цього посібника — зібрати для **Digilent PYNQ-Z1** компактний дистрибутив
на основі Yocto Scarthgap, де **кожен замінний елемент** компілюється з
відкритих джерел із зафіксованими контрольними сумами й проходить поетапну
перевірку в емуляції та на фізичній платі.

### 1.1. Основні вузли Zynq-7000 і скорочення в тексті

Кристал Zynq-7000 поєднує два домени, які взаємодіють через внутрішні шини та
регістри керування:
- **PS (Processing System) і PL (Programmable Logic)** — двоядерний процесорний
  комплекс ARM Cortex-A9 із контролером пам'яті та матриця програмованої логіки
  серії Artix-7 на одному кристалі;
- **OCM (On-Chip Memory)** — внутрішня статична пам'ять процесора (до 192 КіБ
  доступно на старті), куди заводський завантажувач читає першу програму до
  запуску зовнішньої пам'яті DDR3;
- **SLCR (System Level Control Registers, `0xF8000000`)** — системні регістри
  налаштування PLL, тактів, виводів MIO, трансляторів рівнів між PS і PL та
  стану перезавантаження;
- **PCAP (Processor Configuration Access Port)** — апаратний канал DMA, через
  який процесор записує бітовий потік конфігурації у матрицю PL;
- **`PS7`, `M_AXI_GP0` та `IRQ_F2P` / GIC** — апаратний примітив процесорного
  блока в нетлісті ПЛІС, 32-бітна шина AXI3 від процесора до регістрів у PL і
  лінії переривань від PL до загального контролера переривань ARM (**GIC**);
- **FIT (`.itb` / `image.ub`) і `.dtbo`** — контейнер U-Boot з образами ядра,
  дерева пристроїв і криптографічними підписами та скомпільоване накладення
  (Device Tree Overlay) для опису динамічної периферії PL;
- **`W1C` (Write-1-to-Clear) та `eFUSE`** — регістрові прапорці подій, які
  скидаються записом одиниці у відповідний біт, та незворотні одноразові
  перемички ключів/конфігурації всередині кристала.

```mermaid
flowchart LR
    ROM["Заводський BootROM<br/>(маскова ROM чипа)"] -->|"Читає BOOT.BIN у OCM"| SPL["U-Boot SPL 2026.01<br/>gen_ps7_init_pynq_z1.py<br/>PLL, MIO, DDR3-1066 16-біт"]
    SPL -->|"Читає u-boot.img у DDR3"| UB["U-Boot 2026.01<br/>Перевірка RSA-2048 FIT<br/>Вибір слота A/B через SLCR"]
    UB -->|"Запускає conf-1 / conf-b / conf-axi"| KRN["Linux 7.3.7 + Chrony<br/>zynq-fpga + of-fpga-region<br/>IO_STRICT_DEVMEM"]
    KRN <-->|"PCAP DMA (.dtbo + .bin)<br/>M_AXI_GP0 + IRQ_F2P[0]"| PL["OpenXC7 PL (XC7Z020)<br/>PS7 + axi_led_ctrl<br/>Усунення брязкоту (debounce)"]
```

### 1.2. Профілі образів у складі шару

Шар зберігає як проміжні стендові цілі, що використовувалися під час покрокового
освоєння плати, так і захищені випускні профілі:

| Рецепт образу | Призначення | Завантажувач і FIT | Користувацький доступ і PL |
|---|---|---|---|
| `pynq-z1-mainline-image` | Перша перевірка Linux 7.3.7 поверх штатного завантажувача PYNQ | Готові `BOOT.BIN` і `boot.scr` PYNQ v3.1.1 + перепакований DTB (`stage-boot.sh`) | Стендовий `debug-tweaks`, без власного PL |
| `pynq-z1-integrated-image` | Проміжна перевірка власного `boot.scr` і Yocto FIT зі старим першим етапом | Готовий `BOOT.BIN` PYNQ + зібрані в Yocto `boot.scr` та `pynq-z1-fit-lab` | Стендовий `debug-tweaks`, без власного PL |
| `pynq-z1-spl-image` | Лабораторний образ повного циклу без сторонніх бінарних файлів | Власні `pynq-u-boot-spl-lab`, `u-boot.img`, `boot.scr` та непідписаний `pynq-z1-fit-lab` | `debug-tweaks` (лише для ізольованого стенду), прошивка OpenXC7, `.dtbo`, драйвер ядра, `/dev/mem` та sysfs-утиліти |
| `pynq-z1-release-image` | Однослотовий захищений профіль | `pynq-u-boot-spl-release` (`BOOTDELAY=-2`, без `boot.scr`) + RSA-2048 `pynq-z1-fit-signed` | Паролі заблоковано, вхід лише за SSH-ключем оператора `pynq`, вузький `sudo`, `memtester`, без `/dev/mem`-утиліт |
| `pynq-z1-ab-release-image` | Основний двослотовий захищений профіль з атомарними оновленнями | Той самий RSA-2048 Verified Boot + перемикання `rootfs_a`/`rootfs_b` і автоматичний відкат через регістр стану скидання | 4 розділи (`boot`, `rootfs_a`, `rootfs_b`, `data`), `pynq-ab-update`, `pynq-axi-led.ko` та `IRQ_F2P` |

### 1.3. Чіткі межі та припущення

1. **Незмінний BootROM і збереження плати.** Код первинного завантажувача
   записаний у маскову ROM чипа ([AMD UG585](https://docs.amd.com/r/en-US/ug585-zynq-7000-SoC-TRM/Introduction?contentId=PvZeLartPjz3snIQEJvTLg))
   і програмно не змінюється. У жодному кроці цього посібника не перезаписується
   QSPI-флеш і не програмуються перемички eFUSE: уся робота ведеться з MicroSD
   або ОЗП, а контрольна картка плати залишається недоторканою.
2. **Статус гілки ядра.** Рецепт закріплює **Linux 7.3.7** з
   [kernel.org](https://www.kernel.org/) за SHA-256. Станом на грудень 2026 року
   ця гілка класифікується як `stable` (призначення її довгостроковою LTS
   очікується за [планом супровідників](https://lore.kernel.org/all/2026110241-yarn-tweak-084d@gregkh/),
   але до офіційного оголошення на `kernel.org` не вважається наданим статусом).
3. **Обсяг підсистеми PL.** Реалізовано повний відкритий цикл синтезу й
   інтеграції власного блока AXI3 з перериваннями через OpenXC7, проте відтворення
   штатного PYNQ Base Overlay (HDMI, аудіо, Python-бібліотека `pynq`) виходить за
   межі цієї роботи.
4. **Модель загроз Verified Boot.** Підпис RSA-2048 гарантує цілісність і
   автентичність конфігурацій FIT (`kernel`, `fdt`, `.dtbo`) відносно публічного
   ключа в `u-boot.img` без використання eFUSE. Оскільки BootROM читає
   `BOOT.BIN` з відкритого FAT-розділу без апаратної перевірки RSA, а розділи
   `ext4` не захищені `dm-verity` чи монотонним лічильником відкату версій, ця
   схема захищає польові оновлення від пошкодження чи підміни образу ядра, але не
   розрахована на захист від фізичного доступу зловмисника до SD-картки.

---

## 2. Середовище збірки, конфігурація дистрибутива і швидкий старт

### 2.1. Підготовка хоста Ubuntu та базових шарів Yocto Scarthgap

Збірка виконується звичайним непривілейованим користувачем (не через `sudo`) на
хості Ubuntu 22.04 / 24.04 / 26.04 зі щонайменше 100 ГіБ вільного місця на диску.
Встановіть системні пакунки Yocto та утиліти U-Boot / Device Tree:

```bash
sudo apt update &&
sudo apt install build-essential chrpath cpio debianutils device-tree-compiler \
  diffstat fdisk file gawk gcc git iputils-ping libacl1 liblz4-tool locales \
  mtools python3 python3-git python3-jinja2 python3-pexpect python3-pip \
  python3-subunit socat texinfo u-boot-tools unzip wget xz-utils zstd &&
sudo locale-gen en_US.UTF-8
```

**Дозвіл `userns` у Ubuntu 24.04+ / 26.04:** якщо перевірка
`unshare --user --map-root-user true` повертає `Operation not permitted` через
обмеження AppArmor, не вимикайте захист ядра глобально. Натомість за погодженням
адміністратора можна надати вузький профіль окремій копії інтерпретатора Python
для групи розробника (компроміс безпеки для локальної робочої станції):

```bash
sudo install -d -o root -g root -m 0755 /usr/local/libexec/yocto &&
sudo install -o root -g "$(id -gn)" -m 0750 \
  /usr/bin/python3.12 /usr/local/libexec/yocto/python3 &&
sudo tee /etc/apparmor.d/yocto-bitbake-python >/dev/null <<'EOF' &&
abi <abi/4.0>,
include <tunables/global>

profile yocto-bitbake-python /usr/local/libexec/yocto/python3 flags=(unconfined) {
  userns,
}
EOF
sudo apparmor_parser -r /etc/apparmor.d/yocto-bitbake-python
```

Отримайте зафіксовані ревізії зовнішніх шарів Yocto **Scarthgap** (BitBake 2.8):

| Шар | Репозиторій | Зафіксований коміт |
|---|---|---|
| `poky` | `https://git.yoctoproject.org/poky` | `0096c7084e2bcfb9f136e827a7fe94920744ac6a` |
| `meta-arm` | `https://git.yoctoproject.org/meta-arm` | `0a4b911d9fd63ab29c4532a907fae3282dbdcfe4` |
| `meta-xilinx` | `https://github.com/Xilinx/meta-xilinx.git` | `79fd6ec8b1d373c9b8aa988d51558c250fc81ad3` |
| `meta-openembedded` | `https://github.com/openembedded/meta-openembedded.git` | `96c2c78e13ff1b954715ff3c6d26bddd50a02509` |

```bash
mkdir -p "$HOME/yocto/sources" && cd "$HOME/yocto" &&
git clone --branch scarthgap --single-branch https://git.yoctoproject.org/poky sources/poky &&
git clone --branch scarthgap --single-branch https://git.yoctoproject.org/meta-arm sources/meta-arm &&
git clone --branch scarthgap --single-branch https://github.com/Xilinx/meta-xilinx.git sources/meta-xilinx &&
git clone --branch scarthgap --single-branch https://github.com/openembedded/meta-openembedded.git sources/meta-openembedded &&
git -C sources/poky checkout --detach 0096c7084e2bcfb9f136e827a7fe94920744ac6a &&
git -C sources/meta-arm checkout --detach 0a4b911d9fd63ab29c4532a907fae3282dbdcfe4 &&
git -C sources/meta-xilinx checkout --detach 79fd6ec8b1d373c9b8aa988d51558c250fc81ad3 &&
git -C sources/meta-openembedded checkout --detach 96c2c78e13ff1b954715ff3c6d26bddd50a02509
```

Розмістіть шар `meta-pynq-z1-mainline` у `$HOME/yocto/meta-pynq-z1-mainline`
(виконавши самодостатній скрипт із **Додатка А** наприкінці цього документа).

### 2.2. Ключі випуску та ініціалізація середовища через `TEMPLATECONF`

Перед збіркою захищених образів (`pynq-z1-release-image` або
`pynq-z1-ab-release-image`) підготуйте два ключові артефакти за межами каталогу
збірки:

1. **Публічний SSH-ключ оператора `pynq` (обов'язковий для входу у випускний
   образ).** Випускні рецепти блокують паролі `root` і `pynq` та вимикають
   парольну автентифікацію SSH. Якщо змінна `PYNQ_RELEASE_SSH_PUBKEY_FILE` під
   час виконання `bitbake` порожня, збірка завершиться без помилки, але увійти в
   записаний на плату образ буде неможливо:

   ```bash
   mkdir -p -m 0700 "$HOME/yocto/keys" &&
   ssh-keygen -t ed25519 -N "" -C "pynq-operator" \
     -f "$HOME/yocto/keys/pynq_operator_ed25519"
   ```

2. **Пара ключів RSA-2048 для підпису FIT (потрібна для побітової відтворюваності
   між різними каталогами збірки).** Якщо `PYNQ_FIT_KEY_DIR` не задано, рецепт
   `pynq-fit-keys-native` згенерує випадковий ключ у поточному `TMPDIR`, через що
   хеші `u-boot.img` та `image.ub` змінюватимуться при кожній чистій збірці:

   ```bash
   mkdir -p -m 0700 "$HOME/yocto/keys/fit-keys" &&
   openssl genpkey -algorithm RSA \
     -pkeyopt rsa_keygen_bits:2048 -pkeyopt rsa_keygen_pubexp:65537 \
     -out "$HOME/yocto/keys/fit-keys/pynq-fit.key" &&
   chmod 0600 "$HOME/yocto/keys/fit-keys/pynq-fit.key" &&
   openssl req -batch -new -x509 \
     -key "$HOME/yocto/keys/fit-keys/pynq-fit.key" \
     -out "$HOME/yocto/keys/fit-keys/pynq-fit.crt" \
     -days 3650 -subj "/CN=PYNQ-Z1 Release FIT Key/"
   ```

Ініціалізуйте нове середовище збірки, передавши `TEMPLATECONF` **абсолютним
шляхом** (скрипт `oe-setup-builddir` переходить у каталог збірки до перевірки
шаблону, тому відносний шлях поза `~/yocto` не спрацює):

```bash
export PATH="/usr/local/libexec/yocto:$PATH"
cd "$HOME/yocto" &&
test ! -e build-mainline && test ! -L build-mainline &&
TEMPLATECONF="$HOME/yocto/meta-pynq-z1-mainline/conf/templates/default" \
  source sources/poky/oe-init-build-env build-mainline
```

Шаблон підключає всі потрібні шари без застарілого `meta-pynq-z1` і без
перевизначень `:forcevariable`. Доповніть `conf/local.conf`:

```bitbake
DL_DIR ?= "${TOPDIR}/../build/downloads"
SSTATE_DIR ?= "${TOPDIR}/../build/sstate-cache"

# Дозволяє вхід root без пароля лише у стендовому pynq-z1-spl-image:
EXTRA_IMAGE_FEATURES += "debug-tweaks"

PYNQ_FIT_KEY_DIR = "/home/<user>/yocto/keys/fit-keys"
PYNQ_RELEASE_SSH_PUBKEY_FILE = "/home/<user>/yocto/keys/pynq_operator_ed25519.pub"

# Необов'язково: повністю автономна збірка ПІСЛЯ первинного наповнення DL_DIR:
# BB_NO_NETWORK = "1"

BB_NUMBER_THREADS ?= "16"
PARALLEL_MAKE ?= "-j 16"
```

### 2.3. Збірка образів, індивідуалізація `uEnv.txt` і запис на MicroSD

Перший запуск `bitbake` із порожнім `DL_DIR` потребує доступу до мережі для
завантаження джерел ядра, U-Boot та трьох зафіксованих за SHA-256 архівів
OpenXC7; усі наступні збірки (включно з чистими збірками в нових каталогах)
можуть виконуватися з `BB_NO_NETWORK = "1"`:

```bash
bitbake pynq-z1-spl-image pynq-z1-ab-release-image
```

Записуйте отриманий `.wic` лише на окрему перевірену MicroSD-картку (операція
знищує всі дані на вибраному диску; переконайтеся за `lsblk -o
NAME,PATH,SIZE,MODEL,TRAN,RM,TYPE,MOUNTPOINTS`, що це цілий змінний носій і
жоден його розділ не змонтований), після чого перевірте запис побайтовим
читанням `cmp`:

```bash
SD=/dev/ЗАМІНІТЬ_НА_ПЕРЕВІРЕНИЙ_ДИСК
IMG="$HOME/yocto/build-mainline/tmp/deploy/images/pynq-z1/pynq-z1-ab-release-image-pynq-z1.rootfs.wic"
test "$(lsblk -dnro TYPE "$SD")" = "disk" &&
test -z "$(lsblk -nrpo MOUNTPOINTS "$SD" | tr -d '[:space:]')" &&
sudo dd if="$IMG" of="$SD" bs=4M conv=fsync status=progress &&
sync && sudo blockdev --flushbufs "$SD" &&
sudo cmp -n "$(stat -Lc %s "$IMG")" "$IMG" "$SD"
```
Після запису змонтуйте перший розділ картки (`FAT32`, мітка `boot`), додайте до
`uEnv.txt` індивідуальну MAC-адресу плати й чисто розмонтуйте розділ:

```bash
sudo mkdir -p /mnt/pynq-boot &&
sudo mount /dev/mmcblk0p1 /mnt/pynq-boot &&
printf 'board_ethaddr=b2:08:70:48:39:df\nactive_slot=a\n' | \
  sudo tee /mnt/pynq-boot/uEnv.txt >/dev/null &&
sync && sudo umount /mnt/pynq-boot
```

---

## 3. Завантажувач першого й другого етапів: U-Boot SPL 2026.01 та відкрита ініціалізація PS7 і DDR3

### 3.1. Чому обрано U-Boot SPL замість standalone FSBL

Після ввімкнення живлення в режимі SD BootROM читає заголовок `BOOT.BIN`,
розміщує першу програму в OCM (192 КіБ) і передає їй керування до запуску
зовнішньої ОЗП. У середовищі Yocto цей перший етап можна реалізувати двома
несумісними способами:
- **Standalone FSBL** вимагає підключення додаткових шарів
  `meta-xilinx-standalone`, компіляції окремих бібліотек `xilstandalone` /
  `xilffs` із власним форматом макросів `ps7_init.c/.h` і пакування через
  Bootgen.
- **U-Boot SPL** компілюється з тієї самої кодової бази `GPL-2.0-or-later`, що й
  основний завантажувач, вкладається у `92 КіБ` OCM, напряму включає таблицю
  `ps7_init_gpl.c`, формує готовий `spl/boot.bin` штатною утилітою
  `mkimage -T zynqimage` без Bootgen і завантажує другий етап `u-boot.img` у
  щойно ініціалізовану DDR3.

Тому в проєкті використано маршрут **U-Boot SPL 2026.01** (ревізія
`9a86d4351c5e29db068a2a0e230b74d4fbd55997`) із власним деревом пристроїв
`zynq-pynq-z1-lab.dts` та вимкненими драйверами `ZYNQ_SPI`/`ZYNQ_QSPI` і
командами запису на носії. Перевірити структуру зібраних контейнерів на хості
можна командами:

```bash
dumpimage -l tmp/deploy/images/pynq-z1/pynq-z1-spl-lab/boot.bin
dumpimage -l tmp/deploy/images/pynq-z1/pynq-z1-spl-lab/u-boot.img
fdtget tmp/deploy/images/pynq-z1/pynq-z1-spl-lab/u-boot-spl.dtb / model
```

### 3.2. Програмний синтез `ps7_init_gpl.c` за рівняннями AMD UG585 без Vivado

У дереві U-Boot немає готового профілю PS7 для PYNQ-Z1, а конфігурація сусідньої
плати Zybo Z7-20 несумісна: вона задає 32-бітну шину DDR3 (`0xF8006000 = 0x80`),
вхідний генератор 33,33 МГц і `UART1`, тоді як на PYNQ-Z1 встановлено одну
**16-бітну** мікросхему DDR3 (`0xF8006000 = 0x84`), кварц `PS_CLK` 50 МГц і
консоль `UART0` (`MIO 14..15`).

На етапі первинного запуску плати ми тимчасово використали публічний файл
`ps7_init_gpl.c` (`GPL-2.0-or-later`, SHA-256 `1d977536...`) від плати Digilent
Arty Z7-20: поопераційне порівняння з еталонним `BOOT.BIN` PYNQ-Z1
(`b1c6a833...`) показало збіг усіх налаштувань PLL, DDR3 та MIO за винятком
дільників тактів ПЛІС `FCLK1..3`. Водночас сам файл походив із генератора
Vivado.

Щоб повністю прибрати цю залежність, створено генератор
`recipes-bsp/u-boot/files/gen_ps7_init_pynq_z1.py`, який під час виконання
`do_prepare_pynq_spl` у рецептах `pynq-u-boot-spl-lab` та
`pynq-u-boot-spl-release` розраховує всі 18 таблиць (`684` операції для ревізій
кристала Silicon `1.0`, `2.0` і `3.0`) безпосередньо з параметрів плати та
формул документації:

1. **Генератори PLL і тактове дерево (розд. 25 і табл. 25-6 AMD UG585):** від
   кварцу `50 МГц` обчислюються параметри петльових фільтрів і множники
   `ARM PLL = 26` (`1300 МГц` → ядра Cortex-A9 на `650 МГц` у режимі `6:2:1`),
   `DDR PLL = 21` (`1050 МГц` → `DDR_3X = 525 МГц`, `DDR_2X = 350 МГц`,
   `DCI = 10,096 МГц` за дільників `52 × 2`) та `IO PLL = 20` (`1000 МГц` →
   `GEM0 = 125 МГц`, `QSPI = 200 МГц`, `PCAP = 200 МГц`, `UART0 = 100 МГц`,
   `SDIO0 = 50 МГц`), а також усі чотири штатні такти PL плати PYNQ-Z1:
   `FCLK0 = 100 МГц` (`5 × 2`), `FCLK1 = 142,86 МГц` (`7 × 1`),
   `FCLK2 = 200 МГц` (`5 × 1`) і `FCLK3 = 166,67 МГц` (`3 × 2`).
2. **Мультиплексор MIO 0..53, DDRIOB та скидання периферії:** банк 0 (`MIO 0..15`)
   налаштовується на `LVCMOS 3.3V` (QSPI, `UART0` на `14..15`, скидання PHY на
   `MIO 9`), банк 1 (`MIO 16..53`) — на `LVCMOS 1.8V` (`GEM0 RGMII` на `16..27`,
   `USB0 ULPI` на `28..39`, `SD0` на `40..45` із входом наявності картки
   `MIO 47`, скидання USB на `MIO 46`, `MDIO` на `52..53`). Для 16-бітної шини
   DDR3 у `DDRIOB` вмикаються лише активні байтові лінії `DATA0`/`DIFF0`
   (`0x0672`/`0x0674`), а вільні лінії `DATA1`/`DIFF1` переводяться у вимкнений
   стан із підтяжкою (`0x0800`). Дільники `UART0` (`CD = 124`, `BDIV = 6`) дають
   `115 207 бод` (`+0,006%`), а маски `GPIO` формують імпульси скидання `1 мс` на
   `MIO 46` і `MIO 9`, не зачіпаючи сусідніх розрядів.
3. **Таймінги JEDEC DDR3-1066F і калібрувальні затримки доріжок плати (розд.
   10.6.4 UG585):** для чипа `MT41K256M16` / `MT41J256M16 RE-125` (`256M × 16` =
   512 МіБ, 15 рядків, 10 стовпців, 3 банки, `tCK = 1,9048 нс`, `CL = 7`,
   `CWL = 6`, `BL = 8`, `tRC = 48,91 нс`, `tRAS = 35 нс`, `tFAW = 40 нс`,
   `tRFC = 300 нс`, `tRRD = 10 нс`, `tWR = 15 нс`) розраховуються регістри режимів
   (`MR0 = 0x0930`, `EMR1 = 0x0004`, `EMR2 = 0x0008`) і мапа 15 рядків
   (`0x0F555555`). Із довжин провідників друкованої плати PYNQ-Z1 (`CLK = 25,8 мм`,
   `DQS0/1 = 15,6 / 18,8 мм`, `DQ0/1 = 16,5 / 18,0 мм` при `160 пс/дюйм`) та
   внутрішніх затримок корпусу `XC7Z020-CLG400` обчислюються початкові коефіцієнти
   тренування PHY для чотирьох байтових каналів: `wrlvl_init_ratio`
   (`0x05/0x07/0x00/0x00`), `gatelvl_init_ratio` (`0x9B/0x98/0x76/0x78`),
   `wr_dqs_slave_ratio` (`0x85/0x87/0x7F/0x7C`), `fifo_we_slave_ratio`
   (`0xF0/0xED/0xCB/0xCD`) та зміщені на чверть періоду (`+0x40`)
   `wr_data_slave_ratio` (`0xC5/0xC7/0xBF/0xBC`).

Згенеровані таблиці збіглися з еталонною послідовністю PYNQ-Z1 у всіх `684/684`
операціях. Під час завантаження нового `u-boot-spl.elf` у QEMU `xilinx-zynq-a9`
ядро Linux у `/sys/kernel/debug/clk/clk_summary` підтвердило очікувані частоти
`SLCR` (`armpll = 1300 МГц`, `ddrpll = 1050 МГц`, `iopll = 1000 МГц`,
`fclk0..3 = 100 / 142,86 / 200 / 166,67 МГц`). Водночас емулятор QEMU не моделює
електричних таймінгів DDR3, тренування ліній DQS/DQ, захоплення фази PLL чи
трансляторів рівнів: доказом коректності значень DDR3 до ввімкнення плати є саме
їхній поопераційний збіг із послідовністю Silicon 3.0, яка вже пройшла холодний
старт і навантажувальний тест на фізичній `pynq2`.

### 3.3. Покрокова апаратна валідація завантажувача та пам'яті DDR3

На фізичній платі `pynq2` (адаптер JTAG `003017B843EE`) заміна завантажувача
перевірялася у чотири етапи на попередній ревізії SPL (`boot.bin` `1944cdce...` /
`f0184bce...`, де операції PLL, MIO та DDR3 Silicon 3.0 збігаються з поточним
генератором):

1. **Другий етап U-Boot 2026.01 у ОЗП (`pynq-u-boot-lab`):** завантажено за
   адресою `0x04000000` через TFTP зі штатного U-Boot 2024.01 (`dcache off;
   icache off; go 0x04000000`), перевірено консоль, GEM0 і запуск ядра 7.3.7;
   окремий образ `pynq-z1-integrated-image` дозволив перевірити власний
   `boot.scr` у QEMU та з ОЗП плати.
2. **Перший етап SPL у внутрішній OCM через JTAG:** після розмонтування rootfs і
   скидання карти OCM/SCU у початковий стан BootROM файл `u-boot-spl.elf`
   завантажено через `OpenOCD` у OCM; кристал виконав гілку `Silicon version: 3`,
   ініціалізував 16-бітну DDR3 на 525 МГц, прийняв `u-boot.img` (`fee04583...`)
   і запустив Linux 7.3.7.
3. **Холодний старт із окремої MicroSD (`pynq-z1-spl-image.wic`, `de12ee9d...` →
   `ef23d2ca...`):** після подачі живлення заводський BootROM завантажив власний
   SPL, який з нуля підняв DDR3 525 МГц, передав керування `u-boot.img` і через
   `boot.scr` та `image.ub` запустив Linux 7.3.7 (2 ядра SMP, `MemTotal:
   490264 kB`, копіювання `2×64 МіБ` у `/tmp`, 1 Гбіт/с Ethernet, SSH, один
   програмний `reboot` і два апаратні скидання `PSS_RST_CTRL`). Фрагмент фактичного UART-логу холодного старту `pynq2`:

   ```text
   U-Boot SPL 2026.01-pynq-z1-spl-lab (May 18 2026 - 08:20:36 +0000)
   Silicon version:	3
   Trying to boot from MMC1
   
   U-Boot 2026.01-pynq-z1-spl-lab (May 18 2026 - 08:20:36 +0000)
   CPU:   Zynq 7z020
   Silicon: v3.1
   Model: Digilent PYNQ-Z1 (U-Boot lab)
   DRAM:  ECC disabled 512 MiB
   ...
   [    0.000000] Linux version 7.3.7 (oe-user@oe-host) (arm-poky-linux-gnueabi-gcc (GCC) 13.5.0 ...)
   [    0.000000] OF: fdt: Machine model: Digilent PYNQ-Z1
   ```

4. **Навантажувальна перевірка DDR3 (`memtester 128M 1`):** поверх холодної
   ініціалізації пам'яті цим SPL на запущену тестову картку `pynq2` скопійовано
   бінарний файл `memtester 4.6.0` (штатно входить до складу
   `pynq-z1-release-image` та `pynq-z1-ab-release-image`) і виконано прогін із
   `mlock()` на 128 МіБ протягом `14 хв 08 с`. Усі `16/16` патернів перевірки
   адрес і бітових переходів пройшли зі статусом `ok` (за кімнатної температури;
   холодний старт нового бінарника `boot.bin` `400247b3...` від генератора
   `gen_ps7_init_pynq_z1.py` винесено в контрольний список розд. 8.2).

---

## 4. Ядро Linux 7.3.7, власний Device Tree, мережа і системний час

### 4.1. Конфігурація ядра та власні вихідні файли DTS

Рецепт `linux-pynq-mainline_7.3.7.bb` компілює ядро з архіву `kernel.org` на
основі `multi_v7_defconfig` і фрагмента `pynq-fpga.cfg`, який вмикає підсистему
програмування ПЛІС (`CONFIG_FPGA=y`, `CONFIG_FPGA_MGR_ZYNQ_FPGA=y`,
`CONFIG_FPGA_REGION=y`, `CONFIG_OF_FPGA_REGION=y`), динамічні накладення
(`CONFIG_OF_OVERLAY=y`) та захист фізичної пам'яті (`CONFIG_STRICT_DEVMEM=y`,
`CONFIG_IO_STRICT_DEVMEM=y`).

Після першого запуску ядра 7.3.7 із довідковим DTB офіційного образу
(`scripts/stage-boot.sh`, WIC `91ba9396...`, випадкова MAC `be:e6:00:23:1e:c3`
та адреса DHCP `192.168.68.66`) у рецепті `pynq-z1-linux-dtb_1.0.bb` створено
власні вихідні файли DTS поверх `zynq-7000.dtsi`:
- `zynq-pynq-z1-ps-draft.dts` (`.dtb` SHA-256 `10daf7ea...`) — для однослотового
  лабораторного профілю (`root=/dev/mmcblk0p2 rw rootwait`);
- `zynq-pynq-z1-ps-slota.dts` (`238d1abb...`) і `zynq-pynq-z1-ps-slotb.dts`
  (`c71898e7...`) — для двослотового A/B-профілю (`mmcblk0p2` та `mmcblk0p3` із
  параметрами `rootdelay=2 panic=5`, щоб відсутній або пошкоджений слот не
  зависав на `rootwait`, а гарантовано викликав паніку й теплий скид за 5 с).

### 4.2. Затримка MDIO, формат `/boot/uEnv.txt` та індивідуалізація плати

Випробування на `pynq2` виявили два важливі аспекти налаштування мережі та
конфігурації старту:

1. **Явна адреса PHY прибирає 38-секундну затримку.** Без дочірнього вузла
   `ethernet-phy@0` драйвер `macb` сканував шину MDIO й реєстрував інтерфейс аж
   на `39,54 с`. Додавання `ethernet_phy: ethernet-phy@0 { reg = <0>; };` та
   `phy-handle` скоротило реєстрацію до `1,51 с` (три повторні холодні старти
   дали `1,54 с` / `11,16 с`, `1,52 с` / `10,98 с` та `1,52 с` / `10,67 с`):

   | Конфігурація FIT на `pynq2` | Реєстрація `macb` у логу ядра | Встановлення лінку 1 Гбіт/с |
   |---|---:|---:|
   | Лише MAC, без вузла PHY (`403d0b3d...`) | 39,54 с | 46,91 с |
   | Із явним `ethernet-phy@0` (`7755737a...`) | 1,51 с | 10,91 с |

2. **Конфігураційний файл `/boot/uEnv.txt` для стендового та випускного образів.**
   Спільний DTB не містить фіксованої MAC-адреси, щоб один образ підходив для
   багатьох плат. Натомість U-Boot імпортує білий список змінних із
   `/boot/uEnv.txt` у корені першого FAT32-розділу:
   - у **стендовому образі** (`pynq-z1-spl-image`, скрипт `boot.cmd`) підтримуються
     `board_ethaddr` та `pl_enable_axi`: якщо покласти у корінь FAT-розділу файл
     `fpga.bit` (з `tmp/deploy/images/pynq-z1/pynq-z1-axi-led/fpga.bit`) і задати
     `pl_enable_axi=1`, U-Boot завантажить ПЛІС через `fpga loadb`, залишить
     відкритими транслятори `LVL_SHFTR_EN = 0xF` і запустить `image.ub#conf-axi`;
     інакше вмикається ізоляція `LVL_SHFTR_EN = 0xA` і стартує PS-only `#conf-1`:

     ```text
     board_ethaddr=b2:08:70:48:39:df
     pl_enable_axi=1
     ```

   - у **випускному A/B-образі** (`pynq-z1-ab-release-image`) вбудована команда
     `BOOTCOMMAND` читає `board_ethaddr`, `active_slot` (`a` або `b`) та
     необов'язковий `try_slot` (утиліта `pynq-ab-update` під час атомарного
     перезапису `uEnv.txt` зберігає `board_ethaddr`). Зовнішній `fpga.bit` у
     випускному завантажувачі не читається — ПЛІС програмується вже з Linux
     підписаним вмістом rootfs через `sudo modprobe pynq-fpga-ovl`.

   Приклад адрес стенда (використовуйте власні унікальні адреси у своїй мережі):

   | Плата стенда | `board_ethaddr` у `/boot/uEnv.txt` | Резервація DHCP |
   |---|---|---|
   | `pynq1` | `9e:5c:1a:8a:bf:53` | `192.168.68.81` |
   | `pynq2` | `b2:08:70:48:39:df` | `192.168.68.69` |

Для швидкого налагодження ядра та DTB у лабораторному U-Boot також перевірено
завантаження `pynq-z1-fit-lab/image.ub` через TFTP у ОЗП за адресою `0x10000000`
без запису на SD-картку (`saveenv` вимкнено).

### 4.3. Прапорець `dirty` на розділі FAT32 та синхронізація часу Chrony

На ранніх запусках ядро виводило попередження про некоректне попереднє
розмонтування `/boot`. Побайтовий розбір знімка розділу й коду `fs/fat/inode.c`
у Linux 7.3.7 показав, що `fat_set_state()` не знімає прапорець `dirty` при
чистому `umount`, якщо він уже був виставлений раніше (зміщення `65`: `0x01`
замість `0x00`; монтування на запис до синхронізації годинника також може
змінити 2 байти дати останнього доступу до `image.ub`). Одноразовий ремонт
розмонтованого розділу утилітою `fsck.fat -a -v` (`dosfstools 4.2`, попередньо
перевірений на копіях у `tmpfs`, контрольний знімок `74f53f8d...`) повністю
зняв це попередження.

Через відсутність на PYNQ-Z1 енергонезалежного RTC початковий час при завантаженні
відновлюється з `/etc/timestamp`. Перевірка коду показала, що простий клієнт
BusyBox `ntpd` коригує частоту через `adjtimex()` без передавання `ADJ_MAXERROR`,
тож ядро 7.3.7 залишає годинник у стані `STA_UNSYNC` (`maxerror = 16 000 000 мкс`).
Заміна його на **Chrony 4.5** (`chronyd`, публічний NTP не автентифікується)
забезпечила зняття `STA_UNSYNC` і стабільний статус `Leap status: Normal`
(відхилення ~`1,4 мс`).

---

## 5. Програмована логіка на відкритому стеку OpenXC7: ізоляція доменів, шина AXI3 і переривання `IRQ_F2P`

### 5.1. Автономний PL-дизайн і причина зупинки в `__fiq_svc` без примітива `PS7`

Перший експериментальний проєкт `fpga/pynq-z1-led` ділив зовнішній такт `125 МГц`
(контакт `H16` від Ethernet PHY) для миготіння `LED0` з частотою близько `1 Гц`
(`nextpnr-xilinx` оцінив максимальну частоту трасування у `411,52 МГц`; пряме
завантаження через `openFPGALoader` дало `init 1 done 1`).

Поєднання цього бітового потоку з власним U-Boot SPL виявило важливу особливість
Zynq-7000: якщо завантажувач залишав відкритими всі транслятори рівнів PS–PL
(`SLCR.LVL_SHFTR_EN = 0xF` за адресою `0xF8000900`), а завантажений у матрицю
дизайн **не містив** примітива `PS7`, ядро Linux одразу зупинялося. Зупинка
процесора через `OpenOCD` зафіксувала лічильник команд у векторі швидких
переривань `__fiq_svc` (`0xc0300da0` та `0xc030125c` у `handle_fiq_as_nmi`).

За розділом 7 AMD UG585 та описом оболонки `processing_system7`, старші чотири
входи порту `PS7.IRQF2P[19:16]` інвертуються всередині PS і подаються напряму на
лінії `Core1_nFIQ`, `Core0_nFIQ`, `Core1_nIRQ` та `Core0_nIRQ` (тоді як молодші
`IRQF2P[15:0]` йдуть на спільні переривання GIC SPI з активним високим рівнем).
Найімовірніший механізм зупинки, повністю узгоджений із поведінкою на платі,
полягає в тому, що без інстанційованого `PS7` непідключені лінії межі `PSS`
залишаються у високому стані й після інверсії утримують активний `nFIQ = 0`.
Відповідно:
- для автономних схем без `PS7` стендовий `boot.cmd` вмикає лише напрямок
  `PS → PL` (`LVL_SHFTR_EN = 0xA`) і тримає `FPGA_RST_CTRL = 0xF`;
- для роботи із шиною AXI та перериваннями `main.v` інстанціює макрос `PS7` із
  явною прив'язкою всіх `325/325` входів за `share/yosys/xilinx/cells_xtra.v`.

### 5.2. Контролер `axi_led_ctrl` на шині `M_AXI_GP0`, усунення брязкоту та `IRQ_F2P[0]`

Апаратний блок `axi_led_ctrl.v` + `main.v` працює від такту `FCLKCLK[0]`
(`100 МГц` через `BUFG`), синхронно знімає скидання (`FCLKRESETN[0] &
MAXIGP0ARESETN`) і реалізує підлеглий пристрій **AXI3** у вікні `4 КіБ`
(`0x40000000..0x40000FFF`):

- **Чому потрібна повна підтримка пакетів AXI3 і стробів байтів:** інтерконект
  `M_AXI_GP0` процесора Zynq-7000 під час виконання інструкцій `ldm`/`stm`,
  `memcpy` або вузьких 8/16-бітних записів формує багатотактові транзакції
  `INCR`/`WRAP` та часткові маски `WSTRB[3:0]`; некоректне формування `RLAST` або
  відповіді поза декодованим вікном призводить до зависання шини процесора. Блок
  підтримує рознесені в часі канали `AW`/`W`, строби `WSTRB`, пакети `FIXED`,
  `INCR`, `WRAP` і повертає `DECERR` (`2'b11`) за межами `4 КіБ` (на кристалі
  підтверджено читання `"PYN1"`, частоту `99,98 МГц`, побайтові записи `WSTRB` та
  читання `ldmia`).
- **Усунення брязкоту контактів (debounce) і генерація переривань:** сигнали
  перемикачів `SW[1:0]` та кнопок `BTN[3:0]` проходять через двоступеневі
  тригери синхронізації та індивідуальні лічильники стабільності на `100 000`
  тактів (`1,0 мс` при `100 МГц`) без хибних спрацювань після скидання.

| Зміщення | Регістр | Доступ | Призначення полів |
|---:|---|---|---|
| `0x00` | `ID_REG` | `RO` | Ідентифікатор периферійного блока `0x50594E31` (`"PYN1"`) |
| `0x04` | `CTRL_REG` | `RW` | `[3:0]` — ручний стан `LED3..0`; `[7:4]` — маска перехоплення керування від апаратного лічильника |
| `0x08` | `STATUS_REG` | `RO` | `[3:0]` — поточний вихід `leds`, `[5:4]` — стабілізовані `sw[1:0]`, `[9:6]` — стабілізовані `btns[3:0]` |
| `0x0C` | `COUNT_REG` | `RO` | 32-бітний вільний лічильник тактів `aclk` (`100 МГц`) |
| `0x10` | `SCRATCH_REG` | `RW` | Тестовий 32-бітний регістр читання/запису з підтримкою `WSTRB` |
| `0x14` | `IRQ_EN_REG` | `RW` | Маска дозволу переривань `[6:0]`: `[1:0]` — фронти `SW[1:0]`, `[5:2]` — фронти `BTN[3:0]`, `[6]` — програмний тест |
| `0x18` | `IRQ_STAT_REG` | `RW1C` | Зафіксовані прапорці подій `[6:0]`; запис `1` очищує біт (нова подія в тому самому такті має пріоритет) |
| `0x1C` | `IRQ_TRIG_REG` | `WO` | Запис `1` у `[6:0]` виставляє відповідний біт у `IRQ_STAT_REG` для автоматичної перевірки тракту переривань |

Зареєстрований у тригері вихід `irq` (`|(next_irq_stat & irq_en_reg)`) керує
лінією `.IRQF2P({19'b0, pl_irq_f2p0})`, що за таблицею 7-4 AMD UG585 відповідає
перериванню **GIC ID 61** (`GIC_SPI 29`, активний високий рівень
`IRQ_TYPE_LEVEL_HIGH`).

### 5.3. Автономна симуляція й синтез RTL у BitBake

Рецепт `pynq-z1-axi-led-fpga_1.0.bb` виконує симуляцію й синтез без зовнішнього
середовища Apio (і працює з `BB_NO_NETWORK = "1"` після первинного завантаження
архівів у `DL_DIR`):
1. Розпаковує три зафіксовані за SHA-256 архіви Linux x86-64: `tools-openxc7`
   (`2026-09-24`, `45849f8d...`), базу чипа `xc7z020clg400` (`cbe3cf3a...` →
   `.bin` `36fdf665...`) і `tools-oss-cad-suite` (`2026-09-15`, `538eb063...`),
   задаючи `S = "${WORKDIR}/rtl"` для чистого формування SPDX.
2. Запускає у `iverilog`/`vvp` стенд `axi_led_ctrl_tb.v`, який перевіряє рознесені
   записи `AW`/`W`, пакети `INCR`/`WRAP`, `DECERR`, фільтрацію коротких завад
   брязкоту, спрацювання `irq` від `SW`/`BTN`, часткове й повне скидання `W1C`
   та самотест через `IRQ_TRIG_REG`.
3. Виконує синтез і трасування (`yosys` → `nextpnr-xilinx --freq 100` →
   `fasm2frames` → `xc7frames2bit`) без попереджень із досягнутою частотою
   **`123,55 МГц`** при обмеженні `100,00 МГц`.
4. Скрипт `bit2zynqbin.py` вилучає чисте поле `'e'` (`4 045 564` Б, SHA-256
   `e85819ff...`), переставляє байти у 32-бітних словах для DMA `zynq-fpga`
   (синхрослово `66 55 99 aa`) і записує детермінований
   `/lib/firmware/pynq-z1-axi-led.bin` (`SHA-256 cc840c36...`; попередня версія
   без `IRQ_F2P`, випробувана на кристалі `pynq2`, мала суми `8c21c80d...` /
   `175afab6...` при `123,53 МГц`).

---

## 6. Інтеграція PL у ядро Linux: Device Tree Overlays і платформовий драйвер без `/dev/mem`

### 6.1. Відмова від `/dev/mem` і два режими накладання DT Overlays

Доступ через `/dev/mem` заблоковано прапорцями `CONFIG_STRICT_DEVMEM=y` та
`CONFIG_IO_STRICT_DEVMEM=y`, а вузли ПЛІС винесено з базового PS-only DTB у два
накладення для `&fpga_full`:
- **`zynq-pynq-z1-axi-led.dtso`** (`.dtbo` SHA-256 `ce03252c...`; версія до IRQ —
  `fb817dff...`) задає `firmware-name = "pynq-z1-axi-led.bin"`, такт `<&clkc 15>`
  (`FCLK0`) і `interrupts = <0 29 4>;` для динамічного програмування ПЛІС із
  Linux командою `modprobe pynq-fpga-ovl` (~266 мс через PCAP DMA);
- **`zynq-pynq-z1-axi-led-ext.dtso`** (`bdeb8200...`; раніше `fd36a3ff...`)
  містить `external-fpga-config` для стендової конфігурації `image.ub#conf-axi`,
  коли `fpga.bit` із примітивом `PS7` завантажено ще в U-Boot за `pl_enable_axi=1`
  (у випускному завантажувачі `pynq-u-boot-spl-release` активні лише слотові
  конфігурації `conf-1` і `conf-b`, тому ПЛІС там завжди завантажується динамічно
  в Linux).

### 6.2. Будова драйвера `pynq-axi-led.ko` та обробка переривань

Модуль `pynq-axi-led.ko` автоматично завантажується через `eudev` для сумісності
`"openxc7,pynq-z1-axi-led-1.0"`:
1. Вмикає такт `s_axi_aclk` (`FCLK0`), захоплює діапазон `40000000-40000fff` у
   `/proc/iomem` (спроба `mmap` через `/dev/mem` повертає `Operation not
   permitted`) і звіряє ідентифікатор `"PYN1"`.
2. Реєструє світлодіоди `pynq-z1:green:ld0..3` у класі `leds` та атрибути sysfs
   (`device_id`, `fclk_hz`, `cycle_count`, `led_state`, `led_hw_mode`, `switches`,
   `buttons`, `scratch`, `irq_count`, `irq_last_events`, `irq_enable`,
   `irq_trigger`).
3. Підключає двоступеневий обробник `devm_request_threaded_irq(..., IRQF_ONESHOT)`:
   - швидкий обробник `pynq_axi_led_isr_hard` бере перетин `IRQ_STAT & IRQ_EN`
     (не зачіпаючи замаскованих джерел), скидає активні біти записом `W1C` і
     виконує негайне читання `readl(IRQ_STAT)`, щоб виштовхнути буферизований
     запис `M_AXI_GP0` і зняти високий рівень `IRQF2P[0]` до завершення циклу
     переривання в GIC;
   - потоковий обробник `pynq_axi_led_isr_thread` у контексті процесу викликає
     `sysfs_notify(&dev->kobj, NULL, "irq_count")`, пробуджуючи очікування
     `poll(POLLPRI)`.
   Під час `rmmod` ресурси `devm` звільняються у порядку LIFO: спочатку
   вимикається генерація переривань у регістрі `IRQ_EN_REG = 0`, далі звільняється
   IRQ, знімаються з реєстрації пристрої `leds`, звільняється відображення I/O та
   вимикається такт.

На фізичній `pynq2` (збірка `ef23d2ca...`) підтверджено як динамічний запуск
`modprobe pynq-fpga-ovl` (`99,93 МГц`, робота тригера `heartbeat` на LED0,
звільнення `/proc/iomem` після вивантаження модулів), так і старт із
`image.ub#conf-axi` (`99,96 МГц`, відхилення повторного накладання з повідомленням
`already present`). Утиліта `pynq-axi-sysfs-check` перевіряє всі атрибути sysfs,
наявність драйвера у `/proc/interrupts` і доставку події `POLLPRI` після запису
в `irq_trigger`. Фрагмент журналу динамічного програмування ПЛІС і перевірки драйвера на `pynq2`:

```text
[   17.095154] fpga_manager fpga0: writing pynq-z1-axi-led.bin to Xilinx Zynq FPGA Manager
[   17.383436] pynq_fpga_ovl: applied overlay pynq-z1-axi-led.dtbo (changeset 1)
[   17.397629] pynq-axi-led 40000000.axi-led-ctrl: probed OpenXC7 M_AXI_GP0 peripheral ('PYN1', FCLK0=100000000 Hz)
fpga_manager state : operating
/proc/iomem claim  : 40000000-40000fff : 40000000.axi-led-ctrl
sysfs device_id    : 0x50594e31 (PYN1)
CCF fclk_hz / meas : 100000000 Hz / +20040411 cycles in 0.2005 s -> 99.93 MHz
```

---

## 7. Захист завантаження, атомарні A/B-оновлення і побітова відтворюваність

### 7.1. Підпис FIT RSA-2048 і закриття векторів обходу в U-Boot

Щоб виключити запуск непідписаного коду через консоль або зовнішні скрипти,
випускний завантажувач `pynq-u-boot-spl-release` поєднує криптографічну перевірку
з мінімізацією командної поверхні:
- `CONFIG_BOOTDELAY=-2` та `CONFIG_AUTOBOOT_KEYED=y` без `CTRLC` блокують
  переривання автозапуску з UART (захист від ручного входу в оболонку U-Boot);
- вимкнення `DISTRO_DEFAULTS`, зовнішнього `boot.scr`, `LEGACY_IMAGE_FORMAT` і
  `CMD_BOOTZ` закриває можливість підсунути непідписаний скрипт або сирий `zImage`
  в обхід перевірки FIT;
- публічний ключ RSA-2048 з `pynq-fit-keys-native` вбудовується у контрольний DTB
  `u-boot.img` (`41c9ac3d...`) з ознакою `required = "conf"`, а рецепт
  `pynq-z1-fit-signed` підписує конфігурації `image.ub` (`f9e1750e...`).

Перевірити наявність обов'язкового ключа в `u-boot.img` та підпису в `image.ub`
на хості можна так:

```bash
DEPLOY="tmp/deploy/images/pynq-z1"
dumpimage -T flat_dt -p 1 -o /tmp/uboot-ctl.dtb "$DEPLOY/pynq-z1-spl-release/u-boot.img" &&
fdtget /tmp/uboot-ctl.dtb /signature/key-pynq-fit required &&
fdtget -t bx "$DEPLOY/pynq-z1-fit-signed/image.ub" /configurations/conf-1/signature-0 value | head -c 48 && echo
rm -f /tmp/uboot-ctl.dtb
```

У QEMU пошкодження байтів ядра або DTB у `image.ub` зупиняє завантаження з
помилкою `Bad Data Hash`.

### 7.2. Двослотові A/B-оновлення на місці експлуатації та маркер у `SLCR.REBOOT_STATUS`

Схема розмітки `wic/pynq-z1-ab-sd.wks` створює чотири первинні MBR-розділи:
`boot` (FAT32, 128 МіБ з копіями `image_a.ub` та `image_b.ub`), `rootfs_a`
(`mmcblk0p2`), `rootfs_b` (`mmcblk0p3`) і розділ даних `data` (`mmcblk0p4`,
32 МіБ).

Для безпечного автоматичного відкату потрібен одноразовий прапорець у регістрі,
який **зберігає значення під час програмного або panic-перезавантаження**, але
очищується при повному знятті живлення. Перевірка на фізичній `pynq2` виявила
важливу деталь у коді Linux `arch/arm/mach-zynq/slcr.c`: функція
`zynq_slcr_system_restart()` перед записом `PSS_RST_CTRL = 1` виконує
`zynq_slcr_write(reboot & 0xF0FFFFFF, SLCR_REBOOT_STATUS_OFFSET)`, очищуючи біти
`[27:24]`, але **не зачіпаючи старший нібл `[31:28]`** регістра
`SLCR.REBOOT_STATUS` (`0xF8000258`). Тому `BOOTCOMMAND` у
`pynq-z1-spl-release.cfg` використовує саме маску `0xf0000000` і значення
`0xa0000000` (із одинарними лапками `'&'` та `'|'` для парсера Hush):
1. За наявності `try_slot=b` і відсутності маркера `0xa0000000` U-Boot записує
   `0xa0000000` у `0xF8000258` і виконує пробний запуск `image_b.ub#conf-b`.
2. Якщо новий слот не монтується за `rootdelay=2` або викликає паніку, ядро за
   `panic=5` перезапускає кристал через `PSS_RST_CTRL`.
3. На наступному старті U-Boot бачить збережений маркер `0xa0000000` разом із
   непідтвердженим `try_slot=b`, очищує маркер, виводить `Previous trial b
   rebooted before commit - falling back to a` і повертає систему в робочий слот.

Керування слотами з простору користувача виконує C-утиліта
`/usr/sbin/pynq-ab-update` (перевіряє, що `active_slot == booted_slot` і немає
незавершеного `try_slot`, контролює магічні числа `ext4` `0xEF53`, FDT
`0xD00DFEED` і наявність вузлів підпису `/configurations/conf-*/signature*`,
скидає кеш `BLKFLSBUF` + `POSIX_FADV_DONTNEED` перед зворотною перевіркою запису
та атомарно оновлює `uEnv.txt` зі збереженням `board_ethaddr`):

```sh
# 1. Перевірка поточного стану на платі (очікується booted_slot=a active_slot=a try_slot=none):
sudo /usr/sbin/pynq-ab-update status

# 2. Копіювання нових артефактів з хоста й запис у неактивний слот b:
# (на хості): scp rootfs.ext4 image.ub pynq@192.168.68.69:/tmp/
sudo /usr/sbin/pynq-ab-update install /tmp/rootfs.ext4 /tmp/image.ub
sudo reboot

# 3. Після успішного входу в новий слот b — фіксація оновлення:
sudo /usr/sbin/pynq-ab-update status
sudo /usr/sbin/pynq-ab-update commit

# 4. Відкат: якщо виконати після автоматичного аварійного повернення у старий слот,
# команда очистить невдалий try_slot; якщо ж викликати у штатному режимі без try_slot,
# вона перемкне active_slot на другий розділ для ручного повернення після reboot:
sudo /usr/sbin/pynq-ab-update rollback
```

На фізичному кристалі `pynq2` (випускна збірка `69f87cd8...` з тим самим
`u-boot.img` `41c9ac3d...`) двоцикловий тест підтвердив ігнорування 93 серій
`Ctrl-C` у реальному UART, очікуваний `Kernel panic` на порожньому слоті `conf-b`
зі скидом за `panic=5`, збереження `0xa0000000` через `PSS_RST_CTRL`,
автоматичне повернення в `conf-1` та очищення `try_slot=b` командою `rollback`.
Повний цикл запису другого розділу `install a → b → commit` перевірено в QEMU.
Фрагмент реального двоциклового UART-логу відкату на кристалі `pynq2`:

```text
## Loading kernel (any) from FIT Image at 10000000 ...
   Using 'conf-b' configuration
   Verifying Hash Integrity ... sha256,rsa2048:pynq-fit+ OK
...
[    4.966964] VFS: Cannot open root device "/dev/mmcblk0p3" or unknown-block(179,3): error -6
[    5.124126] Kernel panic - not syncing: VFS: Unable to mount root fs on unknown-block(179,3)
[    5.168187] Rebooting in 5 seconds..

U-Boot SPL 2026.01-pynq-z1-spl-release (May 18 2026 - 08:20:36 +0000)
Silicon version:	3
Trying to boot from MMC1
...
Previous trial b rebooted before commit - falling back to a
## Loading kernel (any) from FIT Image at 10000000 ...
   Using 'conf-1' configuration
   Verifying Hash Integrity ... sha256,rsa2048:pynq-fit+ OK
```

### 7.3. Захист ОС та побітова відтворюваність холодної збірки без `sstate-cache`

Випускні образи примусово вилучають `debug-tweaks`, блокують паролі `root:*:` і
`pynq:*:` (`UID/GID 1000:1000`, права `0700` на `/home/pynq`), задають Dropbear
`DROPBEAR_EXTRA_ARGS="-w -s -g"`, виключають `/dev/mem`-утиліту `pynq-axi-check`,
застосовують обмеження `sysctl` (`pynq-hardening`) і встановлюють правило
`/etc/sudoers.d/pynq-operator`, яке дозволяє оператору `pynq` виконувати через
`sudo` лише п'ять команд: `/usr/sbin/pynq-ab-update`, `/sbin/modprobe
pynq-fpga-ovl`, `/sbin/rmmod pynq-fpga-ovl`, `/sbin/rmmod pynq-axi-led` та
`/sbin/reboot`.

Щоб незалежні холодні збірки в різних каталогах і в різний час доби без
спільного `sstate-cache` створювали **побітово однаковий** образ `.wic`, під час
холодного аудиту виявлено й усунено п'ять джерел розбіжностей:
- у `wic/pynq-z1-sd.wks` та `wic/pynq-z1-ab-sd.wks` для всіх розділів `ext4`
  задано фіксовані `--fsuuid` (`6f5c9c10-7b21-4e3a-9d01-50594e51000{2,a,b,d}`);
- до опцій форматування FAT32 додано `mkdosfs --invariant`, що прибирає поточний
  системний час із кореневого запису мітки тому `boot`;
- із `MACHINE_ESSENTIAL_EXTRA_RDEPENDS` у `conf/machine/pynq-z1.conf` вилучено
  зайвий пакет `u-boot-xlnx-scr`, який записував у `/boot` файли з поточною
  міткою `${DATETIME}`;
- у `linux-pynq-mainline_7.3.7.bb` зафіксовано однопотокове стиснення ядра
  `EXTRA_OEMAKE += 'KGZIP="pigz -p 1"'` із `pigz-native` замість системного
  `/usr/bin/gzip` хоста;
- у рецептах із локальними файлами зафіксовано
  `SOURCE_DATE_EPOCH = "${SOURCE_DATE_EPOCH_FALLBACK}"`, а підпис FIT
  використовує спільний `PYNQ_FIT_KEY_DIR`.

Повна холодна офлайн-збірка з нуля (`5297` задач BitBake, порожній `SSTATE_DIR`,
`BB_NO_NETWORK = "1"`, шар відтворено зі скрипта Додатка А в окремому шляху
`/var/tmp/pynq-cold-repro` через `TEMPLATECONF`) дала **нуль байтів різниці** з
основною збіркою `~/yocto/build-mainline` на всіх 15 артефактах, включно з усіма
трьома образами `.wic` (`81a0a793...`, `e214b548...` та 426-мегабайтним
`1dbc2f46...`; окрема перевірка на другій фізичній машині лишається наступним
кроком).

---

## 8. Підсумкова матриця артефактів і контрольний список для плати

### 8.1. Контрольні суми поточної збірки (`DISTRO = "pynq-z1-mainline"` `1.0`)

У таблиці чітко розмежовано середовище перевірки поточного бінарника та статус
попередньої ревізії відповідної підсистеми на фізичному кристалі `pynq2`:

| Артефакт у `tmp/deploy/images/pynq-z1/` | SHA-256 поточної збірки | Де перевірено поточний бінарник | Попередня перевірка підсистеми на кристалі `pynq2` |
|---|---|---|---|
| `pynq-z1-spl-lab/boot.bin` (`gen_ps7_init_pynq_z1.py`) | `41d4d205820668140a7cba7105dd4bbb6713d2fb1182c6c07c9dc8fe40750ce6` | Збіг `684/684` операцій із референсом; старт і `clk_summary` у QEMU | `1944cdce...` (ті самі таймінги DDR3/PLL Silicon 3.0 + `memtester 128M 1`) |
| `pynq-z1-spl-lab/u-boot.img` | `fee045832be3f08983522b5c9d60d3fc73a4f8d69401f233853cb4fa5cb7ebca` | Побітово той самий образ: кристал `pynq2` + QEMU | Холодний SD-старт на `pynq2` (разом із `1944cdce...`) |
| `pynq-z1-spl-release/boot.bin` (`gen_ps7_init_pynq_z1.py`) | `400247b3f8b9c17248a94ffee1d4bafc6e385ebab6524873045320f7a1220125` | Збіг `684/684` операцій; старт Verified Boot у QEMU | `f0184bce...` (двоцикловий тест відкату та 93 серії `Ctrl-C` на `pynq2`) |
| `pynq-z1-spl-release/u-boot.img` (RSA-2048 + A/B SLCR) | `41c9ac3dd1c72077f7568d819b015f64e53ac7266375ab2fdab488f6dae7aa8c` | Побітово той самий образ: кристал `pynq2` + QEMU | Підтверджено відкат `conf-b → panic=5 → conf-1` на `pynq2` |
| `/lib/firmware/pynq-z1-axi-led.bin` (`M_AXI_GP0` + `IRQ_F2P`) | `cc840c36764d3262a927ef3f6fcfe91ae881e67212e87972d2ab83ab890e037f` | Симуляція `iverilog`/`vvp`, `Fmax = 123,55 МГц`, 2 чисті синтези | `175afab6...` (варіант без `IRQ_F2P` перевірено через PCAP DMA на `pynq2`) |
| `devicetree/zynq-pynq-z1-axi-led.dtbo` (runtime + IRQ) | `ce03252c8f74d797166bd686d3689484b9b7710cbf47947531060596b93990bf` | Накладання `fdtoverlay` під час збірки | `fb817dff...` (`modprobe`/`rmmod pynq-fpga-ovl` на `pynq2`) |
| `devicetree/zynq-pynq-z1-axi-led-ext.dtbo` (`#conf-axi` + IRQ) | `bdeb820067c9b2648134dea85b02f7ae41ef27251f1ca3436fd81e8a89269642` | Накладання `fdtoverlay` під час збірки | `fd36a3ff...` (старт `image.ub#conf-axi` на `pynq2`) |
| `zImage` (`Linux 7.3.7`) | `fd9e21779bc0e8c1a42958918963baf43e4b3dac46816d28cd126a53b218ec3f` | Запуск у QEMU з новими образами дистрибутива `1.0` | Ядро з тих самих джерел 7.3.7 перевірено на `pynq2` у FIT `1e9153f9...` |
| `pynq-z1-fit-signed/image.ub` (`conf-1`, `conf-b`, `conf-axi`) | `f9e1750efd96eae9332f2a0e1171c70a1a3968f3ca9ab2cc3c5135409f86a063` | Перевірка RSA-2048 у `pynq-u-boot-spl-release` у QEMU | Попередній підписаний FIT `1e9153f9...` перевірено на `pynq2` |
| `pynq-z1-spl-image-pynq-z1.rootfs.wic` | `81a0a7932e60b0f7c86628fc6777a36a80596861571221d80b23a20c6e3e718f` | Автозапуск у QEMU з перевіркою `clk_summary` і `pynq-axi-led.ko` | Попередній стендовий WIC `ef23d2ca...` перевірено на `pynq2` |
| `pynq-z1-release-image-pynq-z1.rootfs.wic` | `e214b5484381480362833a14213c401a8c99b41833828dbf26321a5a17287355` | Однослотовий захищений WIC з фіксованими UUID | — |
| `pynq-z1-ab-release-image-pynq-z1.rootfs.wic` | `1dbc2f465ea8f517001b5c69a1158747d3dbeeda3218546eec191f1d7de7aa74` | Старт SPL → RSA-2048 FIT → Linux 7.3.7 у QEMU; побітовий збіг перезбірок | Механізм A/B-відкату за `panic=5` підтверджено на `pynq2` |

### 8.2. Контрольний список після ввімкнення плати `pynq2`

Коли живлення плати буде ввімкнено, виконайте три перевірки у наведеному порядку:
1. Вкажіть `PYNQ_RELEASE_SSH_PUBKEY_FILE` у `conf/local.conf`, перезберіть
   `bitbake pynq-z1-ab-release-image`, запишіть `.wic` на окрему тестову
   MicroSD-картку з перевіркою SHA-256 і створіть на першому розділі файл
   `uEnv.txt` із `board_ethaddr` за прикладом із розділу 2.3.
2. Запустіть плату з холодного стану (`Silicon version: 3`) на новому `BOOT.BIN`
   від генератора `gen_ps7_init_pynq_z1.py`, увійдіть за SSH-ключем користувачем
   `pynq` і перевірте частоти `fclk0..3` у `/sys/kernel/debug/clk/clk_summary`.
3. Виконайте `sudo modprobe pynq-fpga-ovl && pynq-axi-sysfs-check`, підтвердивши
   як програмний імпульс `irq_trigger` (`POLLPRI` та лічильник у
   `/proc/interrupts`), так і живі переривання від натискання кнопок `BTN0..3` і
   перемикання `SW0..1`.

---

## Додаток А. Створення експериментального шару

````bash
(
  set -eu
  mkdir -p "$HOME/yocto"
  LAYER="$HOME/yocto/meta-pynq-z1-mainline"
  mkdir "$LAYER"
  mkdir -p "$LAYER/conf"
  mkdir -p "$LAYER/conf/distro"
  mkdir -p "$LAYER/conf/machine"
  mkdir -p "$LAYER/conf/templates/default"
  mkdir -p "$LAYER/recipes-bsp/boot-script"
  mkdir -p "$LAYER/recipes-bsp/boot-script/files"
  mkdir -p "$LAYER/recipes-bsp/devicetree"
  mkdir -p "$LAYER/recipes-bsp/devicetree/files"
  mkdir -p "$LAYER/recipes-bsp/fpga"
  mkdir -p "$LAYER/recipes-bsp/fpga/files"
  mkdir -p "$LAYER/recipes-bsp/images"
  mkdir -p "$LAYER/recipes-bsp/images/files"
  mkdir -p "$LAYER/recipes-bsp/keys"
  mkdir -p "$LAYER/recipes-bsp/u-boot"
  mkdir -p "$LAYER/recipes-bsp/u-boot/files"
  mkdir -p "$LAYER/recipes-core/busybox"
  mkdir -p "$LAYER/recipes-core/busybox/files"
  mkdir -p "$LAYER/recipes-core/images"
  mkdir -p "$LAYER/recipes-core/pynq-ab-update"
  mkdir -p "$LAYER/recipes-core/pynq-ab-update/files"
  mkdir -p "$LAYER/recipes-core/pynq-axi-check"
  mkdir -p "$LAYER/recipes-core/pynq-axi-check/files"
  mkdir -p "$LAYER/recipes-core/pynq-hardening"
  mkdir -p "$LAYER/recipes-core/pynq-hardening/files"
  mkdir -p "$LAYER/recipes-core/pynq-ntpd"
  mkdir -p "$LAYER/recipes-core/pynq-ntpd/files"
  mkdir -p "$LAYER/recipes-core/util-linux"
  mkdir -p "$LAYER/recipes-core/util-linux/files"
  mkdir -p "$LAYER/recipes-devtools/bootgen"
  mkdir -p "$LAYER/recipes-devtools/bootgen/files"
  mkdir -p "$LAYER/recipes-kernel/linux"
  mkdir -p "$LAYER/recipes-kernel/linux/files"
  mkdir -p "$LAYER/recipes-kernel/pynq-axi-led"
  mkdir -p "$LAYER/recipes-kernel/pynq-axi-led/files"
  mkdir -p "$LAYER/recipes-support/chrony"
  mkdir -p "$LAYER/recipes-support/chrony/files"
  mkdir -p "$LAYER/scripts"
  mkdir -p "$LAYER/wic"
  cat > "$LAYER/README.md" <<'PYNQ_MAINLINE_EOF'
# meta-pynq-z1-mainline

Self-contained Yocto Project (**Scarthgap**) BSP and distribution layer (`DISTRO = "pynq-z1-mainline"`, v1.0) for the **Digilent PYNQ-Z1** (`Xilinx Zynq-7000 XC7Z020-1CLG400C`).

## Highlights

- **Open PS7 + 16-bit DDR3-1066 initialization (`U-Boot SPL 2026.01`):** `recipes-bsp/u-boot/files/gen_ps7_init_pynq_z1.py` synthesizes `ps7_init_gpl.c` directly from AMD UG585 register equations, Micron `MT41K256M16` / `MT41J256M16 RE-125` JEDEC timings, and PYNQ-Z1 PCB trace lengths without Vivado or XSCT.
- **Mainline Linux 7.3.7 + Device Tree Overlays:** clean source Device Trees (`slota`/`slotb` with `rootdelay=2 panic=5`), `zynq-fpga` PCAP DMA manager, `of-fpga-region`, and `CONFIG_IO_STRICT_DEVMEM=y`.
- **Self-contained OpenXC7 Verilog synthesis in BitBake:** `pynq-z1-axi-led-fpga` runs `iverilog`/`vvp` simulation and `yosys` → `nextpnr-xilinx` → `prjxray` synthesis from SHA-256-pinned archives, building a 4 KiB `M_AXI_GP0` AXI3 peripheral with 1 ms switch/button debouncing and `IRQ_F2P[0]` (`GIC_SPI 29`).
- **Linux platform driver (`pynq-axi-led.ko`):** registers `leds` class devices (`pynq-z1:green:ld0..3`), sysfs attributes, and a threaded `IRQF_ONESHOT` interrupt handler waking `poll(POLLPRI)` listeners via `sysfs_notify`.
- **RSA-2048 Verified Boot & Atomic A/B Updates:** locked-down `pynq-u-boot-spl-release` (`BOOTDELAY=-2`), 4-partition MBR layout (`boot`, `rootfs_a`, `rootfs_b`, `data`), `/usr/sbin/pynq-ab-update`, and automatic panic fallback using `SLCR.REBOOT_STATUS[31:28]`.

## Quick Start

Initialize a build directory using an **absolute** `TEMPLATECONF` path (with `poky`, `meta-arm`, `meta-xilinx`, and `meta-openembedded` checked out under `sources/`):

```bash
TEMPLATECONF="$HOME/yocto/meta-pynq-z1-mainline/conf/templates/default" \
  source sources/poky/oe-init-build-env build-mainline

# Set PYNQ_RELEASE_SSH_PUBKEY_FILE (and optional PYNQ_FIT_KEY_DIR) in conf/local.conf, then:
bitbake pynq-z1-spl-image pynq-z1-ab-release-image
```

## Licensing

Layer metadata, Python/C utilities, and Verilog RTL are licensed under `MIT` or `GPL-2.0-only` / `GPL-2.0-or-later` as declared in individual `SPDX-License-Identifier` headers and recipe `LICENSE` fields.
PYNQ_MAINLINE_EOF
  cat > "$LAYER/conf/distro/pynq-z1-mainline.conf" <<'PYNQ_MAINLINE_EOF'
require conf/distro/poky.conf

DISTRO = "pynq-z1-mainline"
DISTRO_NAME = "PYNQ-Z1 Mainline OpenXC7 Yocto"
DISTRO_VERSION = "1.0"
DISTRO_CODENAME = "scarthgap"
PYNQ_MAINLINE_EOF
  cat > "$LAYER/conf/layer.conf" <<'PYNQ_MAINLINE_EOF'
BBPATH .= ":${LAYERDIR}"
BBFILES += "${LAYERDIR}/recipes-*/*/*.bb"
BBFILES += "${LAYERDIR}/recipes-*/*/*.bbappend"

BBFILE_COLLECTIONS += "pynqz1mainline"
BBFILE_PATTERN_pynqz1mainline = "^${LAYERDIR}/"
BBFILE_PRIORITY_pynqz1mainline = "9"
LAYERDEPENDS_pynqz1mainline = "core yocto xilinx openembedded-layer networking-layer"
LAYERSERIES_COMPAT_pynqz1mainline = "scarthgap"
PYNQ_MAINLINE_EOF
  cat > "$LAYER/conf/machine/pynq-z1.conf" <<'PYNQ_MAINLINE_EOF'
#@TYPE: Machine
#@NAME: Digilent PYNQ-Z1
#@DESCRIPTION: Standalone Zynq-7000 XC7Z020 PYNQ-Z1 machine configuration (SPL + Mainline Linux + OpenXC7)

require conf/machine/zynq-generic.conf

MACHINEOVERRIDES =. "pynq-z1:"
XILINX_WITH_ESW = ""
MACHINE_ESSENTIAL_EXTRA_RDEPENDS:remove = "u-boot-xlnx-scr"

PREFERRED_PROVIDER_virtual/kernel ?= "linux-pynq-mainline"
KERNEL_IMAGETYPE ?= "zImage"
PYNQ_MAINLINE_EOF
  cat > "$LAYER/conf/templates/default/bblayers.conf.sample" <<'PYNQ_MAINLINE_EOF'
BBLAYERS_CONF_VERSION = "2"

BBPATH = "${TOPDIR}"
BBFILES ?= ""

BBLAYERS ?= " \
  ##OEROOT##/meta \
  ##OEROOT##/meta-poky \
  ##OEROOT##/meta-yocto-bsp \
  ##OEROOT##/../meta-arm/meta-arm-toolchain \
  ##OEROOT##/../meta-arm/meta-arm \
  ##OEROOT##/../meta-xilinx/meta-xilinx-core \
  ##OEROOT##/../meta-openembedded/meta-oe \
  ##OEROOT##/../meta-openembedded/meta-python \
  ##OEROOT##/../meta-openembedded/meta-networking \
  ##OEROOT##/../../meta-pynq-z1-mainline \
"
PYNQ_MAINLINE_EOF
  cat > "$LAYER/conf/templates/default/conf-notes.txt" <<'PYNQ_MAINLINE_EOF'
Common targets for Digilent PYNQ-Z1 (DISTRO = "pynq-z1-mainline"):
    pynq-z1-ab-release-image  (Verified Boot RSA-2048 + dual-slot A/B + OpenXC7 PL)
    pynq-z1-release-image     (Verified Boot RSA-2048 single-slot hardened image)
    pynq-z1-spl-image         (Lab image with custom SPL, boot.scr, and debug tools)
PYNQ_MAINLINE_EOF
  cat > "$LAYER/conf/templates/default/local.conf.sample" <<'PYNQ_MAINLINE_EOF'
MACHINE ?= "pynq-z1"
DISTRO ?= "pynq-z1-mainline"

CONF_VERSION = "2"

# For bit-for-bit reproducible Verified Boot builds across clean directories,
# supply a fixed RSA-2048 key directory (pynq-fit.key + pynq-fit.crt):
# PYNQ_FIT_KEY_DIR = "/abs/path/to/fit-keys"

# Before flashing release images to an SD card, provide the operator SSH public key:
# PYNQ_RELEASE_SSH_PUBKEY_FILE = "/abs/path/to/operator_ed25519.pub"
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-bsp/boot-script/files/boot.cmd" <<'PYNQ_MAINLINE_EOF'
# Load optional per-board MAC and optional PL bitstream, then boot FIT.
setenv bootargs
setenv board_ethaddr
setenv pl_enable_axi
setenv pl_bit_loaded 0
if fatload mmc 0:1 0x03100000 uEnv.txt; then
    if env import -t -r 0x03100000 ${filesize} board_ethaddr pl_enable_axi; then
        if test -n "${board_ethaddr}"; then
            env set -f ethaddr "${board_ethaddr}"
        fi
    fi
fi
if fatload mmc 0:1 0x04000000 fpga.bit; then
    if fpga loadb 0 0x04000000 ${filesize}; then
        setenv pl_bit_loaded 1
    fi
fi
if test "${pl_enable_axi}" = "1" && test "${pl_bit_loaded}" = "1"; then
    if fatload mmc 0:1 0x10000000 image.ub; then
        bootm 0x10000000#conf-axi
    fi
else
    mw.l 0xf8000008 0xdf0d
    mw.l 0xf8000240 0xf
    mw.l 0xf8000900 0x0
    mw.l 0xf8000900 0xa
    mw.l 0xf8000004 0x767b
    if fatload mmc 0:1 0x10000000 image.ub; then
        bootm 0x10000000
    fi
fi
echo "PYNQ-Z1 SD boot failed"
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-bsp/boot-script/pynq-z1-boot-script_1.0.bb" <<'PYNQ_MAINLINE_EOF'
SUMMARY = "Experimental PYNQ-Z1 SD boot script"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"
COMPATIBLE_MACHINE = "^pynq-z1$"
PACKAGE_ARCH = "${MACHINE_ARCH}"

SRC_URI = "file://boot.cmd"
S = "${WORKDIR}"
B = "${WORKDIR}/build"

DEPENDS = "u-boot-mkimage-native"
inherit deploy

do_compile() {
    mkimage -A arm -O linux -T script -C none \
        -n "PYNQ-Z1 SD boot" -d ${WORKDIR}/boot.cmd ${B}/boot.scr
}

do_deploy() {
    install -Dm 0644 ${B}/boot.scr ${DEPLOYDIR}/pynq-z1-boot-script/boot.scr
}
addtask deploy after do_compile before do_build
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-bsp/devicetree/files/zynq-pynq-z1-axi-led-ext.dtso" <<'PYNQ_MAINLINE_EOF'
// SPDX-License-Identifier: GPL-2.0-only
/dts-v1/;
/plugin/;

&fpga_full {
	#address-cells = <1>;
	#size-cells = <1>;
	external-fpga-config;

	axi-led-ctrl@40000000 {
		compatible = "openxc7,pynq-z1-axi-led-1.0";
		reg = <0x40000000 0x1000>;
		clocks = <&clkc 15>;
		clock-names = "s_axi_aclk";
		interrupt-parent = <&intc>;
		interrupts = <0 29 4>;
	};
};
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-bsp/devicetree/files/zynq-pynq-z1-axi-led.dtso" <<'PYNQ_MAINLINE_EOF'
// SPDX-License-Identifier: GPL-2.0-only
/dts-v1/;
/plugin/;

&fpga_full {
	#address-cells = <1>;
	#size-cells = <1>;
	firmware-name = "pynq-z1-axi-led.bin";

	axi-led-ctrl@40000000 {
		compatible = "openxc7,pynq-z1-axi-led-1.0";
		reg = <0x40000000 0x1000>;
		clocks = <&clkc 15>;
		clock-names = "s_axi_aclk";
		interrupt-parent = <&intc>;
		interrupts = <0 29 4>;
	};
};
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-bsp/devicetree/files/zynq-pynq-z1-ps-draft.dts" <<'PYNQ_MAINLINE_EOF'
// SPDX-License-Identifier: GPL-2.0-only
/dts-v1/;

#include "zynq-7000.dtsi"

/ {
	model = "Digilent PYNQ-Z1";
	compatible = "digilent,pynq-z1", "xlnx,zynq-7000";

	aliases {
		ethernet0 = &gem0;
		mmc0 = &sdhci0;
		serial0 = &uart0;
	};

	memory@0 {
		device_type = "memory";
		reg = <0x00000000 0x20000000>;
	};

	chosen {
		bootargs = "root=/dev/mmcblk0p2 rw rootfstype=ext4 rootwait devtmpfs.mount=1 clk_ignore_unused";
		stdout-path = "serial0:115200n8";
	};
};

&cpu0 {
	operating-points = <
		650000 1000000
		325000 1000000
	>;
};

&clkc {
	ps-clk-frequency = <50000000>;
};

&uart0 {
	status = "okay";
};

&sdhci0 {
	status = "okay";
};

&gem0 {
	status = "okay";
	phy-mode = "rgmii-id";
	phy-handle = <&ethernet_phy>;

	ethernet_phy: ethernet-phy@0 {
		reg = <0>;
	};
};
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-bsp/devicetree/files/zynq-pynq-z1-ps-slota.dts" <<'PYNQ_MAINLINE_EOF'
// SPDX-License-Identifier: GPL-2.0-only
#include "zynq-pynq-z1-ps-draft.dts"

/ {
	chosen {
		bootargs = "root=/dev/mmcblk0p2 rw rootfstype=ext4 rootdelay=2 devtmpfs.mount=1 clk_ignore_unused panic=5";
		stdout-path = "serial0:115200n8";
	};
};
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-bsp/devicetree/files/zynq-pynq-z1-ps-slotb.dts" <<'PYNQ_MAINLINE_EOF'
// SPDX-License-Identifier: GPL-2.0-only
#include "zynq-pynq-z1-ps-draft.dts"

/ {
	chosen {
		bootargs = "root=/dev/mmcblk0p3 rw rootfstype=ext4 rootdelay=2 devtmpfs.mount=1 clk_ignore_unused panic=5";
		stdout-path = "serial0:115200n8";
	};
};
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-bsp/devicetree/pynq-z1-linux-dtb_1.0.bb" <<'PYNQ_MAINLINE_EOF'
SUMMARY = "Experimental Linux device tree for PYNQ-Z1"
COMPATIBLE_MACHINE = "^pynq-z1$"

SRC_URI = "file://zynq-pynq-z1-ps-draft.dts \
    file://zynq-pynq-z1-ps-slota.dts \
    file://zynq-pynq-z1-ps-slotb.dts \
    file://zynq-pynq-z1-axi-led.dtso \
    file://zynq-pynq-z1-axi-led-ext.dtso"
DT_FILES = "zynq-pynq-z1-ps-draft.dts \
    zynq-pynq-z1-ps-slota.dts \
    zynq-pynq-z1-ps-slotb.dts \
    zynq-pynq-z1-axi-led.dtso \
    zynq-pynq-z1-axi-led-ext.dtso"

inherit devicetree

SOURCE_DATE_EPOCH = "${SOURCE_DATE_EPOCH_FALLBACK}"
PROVIDES = ""

do_install:append() {
    install -Dm 0644 ${B}/zynq-pynq-z1-axi-led.dtbo \
        ${D}${nonarch_base_libdir}/firmware/pynq-z1-axi-led.dtbo
}

FILES:${PN} += "${nonarch_base_libdir}/firmware/pynq-z1-axi-led.dtbo"
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-bsp/fpga/files/axi_led_ctrl.v" <<'PYNQ_MAINLINE_EOF'
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps
`default_nettype none

/*
 * Zynq-7000 M_AXI_GP0 AXI3 32-bit slave register peripheral with PL->PS IRQ
 * Mapped 4 KiB aperture: 0x4000_0000 .. 0x4000_0FFF (outside -> DECERR 2'b11)
 *   0x00 ID_REG       (RO)  : 32'h5059_4E31 ("PYN1")
 *   0x04 CTRL_REG     (RW)  : [3:0] manual LED state, [7:4] per-LED override enable
 *   0x08 STATUS_REG   (RO)  : {22'b0, btns_deb[3:0], sw_deb[1:0], leds[3:0]}
 *   0x0C COUNT_REG    (RO)  : 32-bit free-running cycle counter on aclk (100 MHz)
 *   0x10 SCRATCH_REG  (RW)  : 32-bit read/write test register (supports WSTRB)
 *   0x14 IRQ_EN_REG   (RW)  : [6:0] IRQ enable ([1:0]=SW, [5:2]=BTN, [6]=SW_TRIG)
 *   0x18 IRQ_STAT_REG (RW1C): [6:0] latched pending events (write 1 to clear)
 *   0x1C IRQ_TRIG_REG (WO)  : [6:0] write 1 to inject event into IRQ_STAT_REG
 */
module axi_led_ctrl #(
    parameter integer ID_WIDTH        = 12,
    parameter integer BLINK_BIT       = 26,
    parameter integer DEBOUNCE_CYCLES = 100000
) (
    input  wire                  aclk,
    input  wire                  aresetn,

    input  wire [ID_WIDTH-1:0]   s_axi_awid,
    input  wire [31:0]           s_axi_awaddr,
    input  wire [3:0]            s_axi_awlen,
    input  wire [1:0]            s_axi_awburst,
    input  wire                  s_axi_awvalid,
    output reg                   s_axi_awready,

    input  wire [31:0]           s_axi_wdata,
    input  wire [3:0]            s_axi_wstrb,
    input  wire                  s_axi_wlast,
    input  wire                  s_axi_wvalid,
    output reg                   s_axi_wready,

    output reg  [ID_WIDTH-1:0]   s_axi_bid,
    output reg  [1:0]            s_axi_bresp,
    output reg                   s_axi_bvalid,
    input  wire                  s_axi_bready,

    input  wire [ID_WIDTH-1:0]   s_axi_arid,
    input  wire [31:0]           s_axi_araddr,
    input  wire [3:0]            s_axi_arlen,
    input  wire [1:0]            s_axi_arburst,
    input  wire                  s_axi_arvalid,
    output reg                   s_axi_arready,

    output reg  [ID_WIDTH-1:0]   s_axi_rid,
    output reg  [31:0]           s_axi_rdata,
    output reg  [1:0]            s_axi_rresp,
    output wire                  s_axi_rlast,
    output reg                   s_axi_rvalid,
    input  wire                  s_axi_rready,

    input  wire [1:0]            sw,
    input  wire [3:0]            btns,
    output wire [3:0]            leds,
    output reg                   irq
);
    localparam [1:0] AXI_RESP_OKAY   = 2'b00;
    localparam [1:0] AXI_RESP_DECERR = 2'b11;

    function addr_in_4k_window(input [31:0] addr);
        begin
            addr_in_4k_window = (addr[29:12] == 18'd0);
        end
    endfunction

    function [31:0] axi_next_addr(
        input [31:0] addr,
        input [1:0]  burst,
        input [3:0]  burst_len
    );
        reg [31:0] wrap_mask;
        begin
            wrap_mask = {26'd0, burst_len, 2'b11};
            case (burst)
                2'b00:   axi_next_addr = addr; // FIXED
                2'b10:   axi_next_addr = (addr & ~wrap_mask) | ((addr + 32'd4) & wrap_mask); // WRAP
                default: axi_next_addr = addr + 32'd4; // INCR
            endcase
        end
    endfunction

    // 2-FF input synchronizers + per-channel debounce + edge detector for {btns[3:0], sw[1:0]}
    reg [1:0] sw_meta = 2'b00, sw_sync = 2'b00;
    reg [3:0] btns_meta = 4'b0000, btns_sync = 4'b0000;
    always @(posedge aclk) begin
        if (!aresetn) begin
            sw_meta   <= 2'b00;
            sw_sync   <= 2'b00;
            btns_meta <= 4'b0000;
            btns_sync <= 4'b0000;
        end else begin
            sw_meta   <= sw;
            sw_sync   <= sw_meta;
            btns_meta <= btns;
            btns_sync <= btns_meta;
        end
    end

    localparam integer DEB_TOP = (DEBOUNCE_CYCLES > 1) ? (DEBOUNCE_CYCLES - 1) : 0;
    wire [5:0] raw_in = {btns_sync, sw_sync};
    reg  [5:0] deb_state;
    reg  [5:0] deb_edge;
    reg        deb_init  = 1'b0;
    reg  [1:0] init_wait = 2'd0;

    always @(posedge aclk) begin
        if (!aresetn) begin
            deb_init  <= 1'b0;
            init_wait <= 2'd0;
        end else if (!deb_init) begin
            if (init_wait == 2'd2)
                deb_init <= 1'b1;
            else
                init_wait <= init_wait + 2'd1;
        end
    end

    genvar ch;
    generate
        for (ch = 0; ch < 6; ch = ch + 1) begin : gen_debounce
            reg [19:0] cnt = 20'd0;
            always @(posedge aclk) begin
                if (!aresetn) begin
                    deb_state[ch] <= 1'b0;
                    deb_edge[ch]  <= 1'b0;
                    cnt           <= 20'd0;
                end else if (!deb_init) begin
                    deb_edge[ch] <= 1'b0;
                    cnt          <= 20'd0;
                    if (init_wait == 2'd2)
                        deb_state[ch] <= raw_in[ch];
                end else if (raw_in[ch] == deb_state[ch]) begin
                    cnt          <= 20'd0;
                    deb_edge[ch] <= 1'b0;
                end else if (cnt == DEB_TOP[19:0]) begin
                    deb_state[ch] <= raw_in[ch];
                    cnt           <= 20'd0;
                    deb_edge[ch]  <= 1'b1;
                end else begin
                    cnt          <= cnt + 20'd1;
                    deb_edge[ch] <= 1'b0;
                end
            end
        end
    endgenerate

    wire [1:0] sw_deb   = deb_state[1:0];
    wire [3:0] btns_deb = deb_state[5:2];

    // Free-running counter and registers
    reg [31:0] cycle_count  = 32'd0;
    reg [31:0] ctrl_reg     = 32'd0;
    reg [31:0] scratch_reg  = 32'd0;
    reg [6:0]  irq_en_reg   = 7'd0;
    reg [6:0]  irq_stat_reg = 7'd0;
    reg [6:0]  w1c_pulse    = 7'd0;
    reg [6:0]  trig_pulse   = 7'd0;

    wire [3:0] hw_leds = {3'b000, cycle_count[BLINK_BIT]};
    genvar g;
    generate
        for (g = 0; g < 4; g = g + 1) begin : gen_leds
            assign leds[g] = ctrl_reg[g + 4] ? ctrl_reg[g] : hw_leds[g];
        end
    endgenerate

    always @(posedge aclk) begin
        if (!aresetn)
            cycle_count <= 32'd0;
        else
            cycle_count <= cycle_count + 32'd1;
    end

    // AXI3 Write FSM (supports decoupled AW/W arrival, WSTRB, FIXED/INCR/WRAP, 4 KiB decode)
    reg                aw_active   = 1'b0;
    reg [ID_WIDTH-1:0] aw_id_q     = {ID_WIDTH{1'b0}};
    reg [31:0]         aw_addr_q   = 32'd0;
    reg [3:0]          aw_len_q    = 4'd0;
    reg [1:0]          aw_burst_q  = 2'b01;
    reg                aw_err_q    = 1'b0;

    reg                w_buffered  = 1'b0;
    reg [31:0]         w_data_q    = 32'd0;
    reg [3:0]          w_strb_q    = 4'd0;
    reg                w_last_q    = 1'b0;

    wire aw_fire = s_axi_awvalid && s_axi_awready;
    wire w_fire  = s_axi_wvalid  && s_axi_wready;

    task apply_reg_write(
        input [31:0] addr,
        input [31:0] data,
        input [3:0]  strb
    );
        begin
            if (addr_in_4k_window(addr) && addr[11:6] == 6'd0) begin
                case (addr[5:2])
                    4'h1: begin
                        if (strb[0]) ctrl_reg[7:0]   <= data[7:0];
                        if (strb[1]) ctrl_reg[15:8]  <= data[15:8];
                        if (strb[2]) ctrl_reg[23:16] <= data[23:16];
                        if (strb[3]) ctrl_reg[31:24] <= data[31:24];
                    end
                    4'h4: begin
                        if (strb[0]) scratch_reg[7:0]   <= data[7:0];
                        if (strb[1]) scratch_reg[15:8]  <= data[15:8];
                        if (strb[2]) scratch_reg[23:16] <= data[23:16];
                        if (strb[3]) scratch_reg[31:24] <= data[31:24];
                    end
                    4'h5: begin
                        if (strb[0]) irq_en_reg <= data[6:0];
                    end
                    4'h6: begin
                        if (strb[0]) w1c_pulse <= data[6:0];
                    end
                    4'h7: begin
                        if (strb[0]) trig_pulse <= data[6:0];
                    end
                    default: ;
                endcase
            end
        end
    endtask

    wire [6:0] next_irq_stat = (irq_stat_reg & ~w1c_pulse) | {1'b0, deb_edge} | trig_pulse;

    always @(posedge aclk) begin
        if (!aresetn) begin
            irq_stat_reg <= 7'd0;
            irq          <= 1'b0;
        end else begin
            irq_stat_reg <= next_irq_stat;
            irq          <= |(next_irq_stat & irq_en_reg);
        end
    end

    always @(posedge aclk) begin
        if (!aresetn) begin
            s_axi_awready <= 1'b1;
            s_axi_wready  <= 1'b1;
            s_axi_bvalid  <= 1'b0;
            s_axi_bid     <= {ID_WIDTH{1'b0}};
            s_axi_bresp   <= AXI_RESP_OKAY;
            aw_active     <= 1'b0;
            aw_err_q      <= 1'b0;
            w_buffered    <= 1'b0;
            ctrl_reg      <= 32'd0;
            scratch_reg   <= 32'd0;
            irq_en_reg    <= 7'd0;
            w1c_pulse     <= 7'd0;
            trig_pulse    <= 7'd0;
        end else begin
            w1c_pulse  <= 7'd0;
            trig_pulse <= 7'd0;
            if (s_axi_bvalid && s_axi_bready) begin
                s_axi_bvalid  <= 1'b0;
                s_axi_awready <= 1'b1;
                s_axi_wready  <= 1'b1;
            end

            if (aw_fire && w_fire) begin
                apply_reg_write(s_axi_awaddr, s_axi_wdata, s_axi_wstrb);
                if (s_axi_wlast) begin
                    s_axi_awready <= 1'b0;
                    s_axi_wready  <= 1'b0;
                    s_axi_bid     <= s_axi_awid;
                    s_axi_bresp   <= addr_in_4k_window(s_axi_awaddr) ? AXI_RESP_OKAY : AXI_RESP_DECERR;
                    s_axi_bvalid  <= 1'b1;
                end else begin
                    aw_active     <= 1'b1;
                    aw_id_q       <= s_axi_awid;
                    aw_len_q      <= s_axi_awlen;
                    aw_burst_q    <= s_axi_awburst;
                    aw_err_q      <= !addr_in_4k_window(s_axi_awaddr);
                    aw_addr_q     <= axi_next_addr(s_axi_awaddr, s_axi_awburst, s_axi_awlen);
                    s_axi_awready <= 1'b0;
                    s_axi_wready  <= 1'b1;
                end
            end else if (aw_fire && w_buffered) begin
                apply_reg_write(s_axi_awaddr, w_data_q, w_strb_q);
                w_buffered <= 1'b0;
                if (w_last_q) begin
                    s_axi_awready <= 1'b0;
                    s_axi_wready  <= 1'b0;
                    s_axi_bid     <= s_axi_awid;
                    s_axi_bresp   <= addr_in_4k_window(s_axi_awaddr) ? AXI_RESP_OKAY : AXI_RESP_DECERR;
                    s_axi_bvalid  <= 1'b1;
                end else begin
                    aw_active     <= 1'b1;
                    aw_id_q       <= s_axi_awid;
                    aw_len_q      <= s_axi_awlen;
                    aw_burst_q    <= s_axi_awburst;
                    aw_err_q      <= !addr_in_4k_window(s_axi_awaddr);
                    aw_addr_q     <= axi_next_addr(s_axi_awaddr, s_axi_awburst, s_axi_awlen);
                    s_axi_awready <= 1'b0;
                    s_axi_wready  <= 1'b1;
                end
            end else if (aw_fire) begin
                aw_active     <= 1'b1;
                aw_id_q       <= s_axi_awid;
                aw_addr_q     <= s_axi_awaddr;
                aw_len_q      <= s_axi_awlen;
                aw_burst_q    <= s_axi_awburst;
                aw_err_q      <= 1'b0;
                s_axi_awready <= 1'b0;
            end else if (w_fire && aw_active) begin
                apply_reg_write(aw_addr_q, s_axi_wdata, s_axi_wstrb);
                if (s_axi_wlast) begin
                    aw_active    <= 1'b0;
                    s_axi_wready <= 1'b0;
                    s_axi_bid    <= aw_id_q;
                    s_axi_bresp  <= (aw_err_q || !addr_in_4k_window(aw_addr_q)) ? AXI_RESP_DECERR : AXI_RESP_OKAY;
                    s_axi_bvalid <= 1'b1;
                end else begin
                    aw_err_q  <= aw_err_q || !addr_in_4k_window(aw_addr_q);
                    aw_addr_q <= axi_next_addr(aw_addr_q, aw_burst_q, aw_len_q);
                end
            end else if (w_fire && !aw_active) begin
                w_buffered   <= 1'b1;
                w_data_q     <= s_axi_wdata;
                w_strb_q     <= s_axi_wstrb;
                w_last_q     <= s_axi_wlast;
                s_axi_wready <= 1'b0;
            end
        end
    end

    // AXI3 Read FSM (supports single-beat and FIXED/INCR/WRAP bursts with RID + RLAST + 4 KiB decode)
    reg [3:0]  rd_beats_left = 4'd0;
    reg [3:0]  rd_len_q      = 4'd0;
    reg [31:0] rd_addr_q     = 32'd0;
    reg [1:0]  rd_burst_q    = 2'b01;

    assign s_axi_rlast = (rd_beats_left == 4'd0);

    function [31:0] read_reg_mux(input [31:0] addr);
        begin
            if (!addr_in_4k_window(addr) || addr[11:6] != 6'd0) begin
                read_reg_mux = 32'h0000_0000;
            end else begin
                case (addr[5:2])
                    4'h0: read_reg_mux = 32'h5059_4E31; // "PYN1"
                    4'h1: read_reg_mux = ctrl_reg;
                    4'h2: read_reg_mux = {22'd0, btns_deb, sw_deb, leds};
                    4'h3: read_reg_mux = cycle_count;
                    4'h4: read_reg_mux = scratch_reg;
                    4'h5: read_reg_mux = {25'd0, irq_en_reg};
                    4'h6: read_reg_mux = {25'd0, irq_stat_reg};
                    default: read_reg_mux = 32'h0000_0000;
                endcase
            end
        end
    endfunction

    wire [31:0] next_rd_addr = axi_next_addr(rd_addr_q, rd_burst_q, rd_len_q);

    always @(posedge aclk) begin
        if (!aresetn) begin
            s_axi_arready <= 1'b1;
            s_axi_rvalid  <= 1'b0;
            s_axi_rid     <= {ID_WIDTH{1'b0}};
            s_axi_rdata   <= 32'd0;
            s_axi_rresp   <= AXI_RESP_OKAY;
            rd_beats_left <= 4'd0;
            rd_len_q      <= 4'd0;
            rd_addr_q     <= 32'd0;
            rd_burst_q    <= 2'b01;
        end else begin
            if (s_axi_arvalid && s_axi_arready) begin
                s_axi_arready <= 1'b0;
                s_axi_rid     <= s_axi_arid;
                s_axi_rdata   <= read_reg_mux(s_axi_araddr);
                s_axi_rresp   <= addr_in_4k_window(s_axi_araddr) ? AXI_RESP_OKAY : AXI_RESP_DECERR;
                s_axi_rvalid  <= 1'b1;
                rd_beats_left <= s_axi_arlen;
                rd_len_q      <= s_axi_arlen;
                rd_addr_q     <= s_axi_araddr;
                rd_burst_q    <= s_axi_arburst;
            end else if (s_axi_rvalid && s_axi_rready) begin
                if (rd_beats_left == 4'd0) begin
                    s_axi_rvalid  <= 1'b0;
                    s_axi_arready <= 1'b1;
                end else begin
                    rd_beats_left <= rd_beats_left - 4'd1;
                    rd_addr_q     <= next_rd_addr;
                    s_axi_rdata   <= read_reg_mux(next_rd_addr);
                    s_axi_rresp   <= addr_in_4k_window(next_rd_addr) ? AXI_RESP_OKAY : AXI_RESP_DECERR;
                end
            end
        end
    end
endmodule

`default_nettype wire
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-bsp/fpga/files/axi_led_ctrl_tb.v" <<'PYNQ_MAINLINE_EOF'
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps
`default_nettype none

module axi_led_ctrl_tb;
    reg         aclk = 1'b0;
    reg         aresetn = 1'b0;

    reg  [11:0] awid = 12'd0;
    reg  [31:0] awaddr = 32'd0;
    reg  [3:0]  awlen = 4'd0;
    reg  [1:0]  awburst = 2'b01;
    reg         awvalid = 1'b0;
    wire        awready;

    reg  [31:0] wdata = 32'd0;
    reg  [3:0]  wstrb = 4'hF;
    reg         wlast = 1'b0;
    reg         wvalid = 1'b0;
    wire        wready;

    wire [11:0] bid;
    wire [1:0]  bresp;
    wire        bvalid;
    reg         bready = 1'b1;

    reg  [11:0] arid = 12'd0;
    reg  [31:0] araddr = 32'd0;
    reg  [3:0]  arlen = 4'd0;
    reg  [1:0]  arburst = 2'b01;
    reg         arvalid = 1'b0;
    wire        arready;

    wire [11:0] rid;
    wire [31:0] rdata;
    wire [1:0]  rresp;
    wire        rlast;
    wire        rvalid;
    reg         rready = 1'b1;

    reg  [1:0]  sw = 2'b10;
    reg  [3:0]  btns = 4'b0101;
    wire [3:0]  leds;
    wire        irq;

    axi_led_ctrl #(
        .ID_WIDTH(12),
        .BLINK_BIT(2),
        .DEBOUNCE_CYCLES(4)
    ) dut (
        .aclk(aclk),
        .aresetn(aresetn),
        .s_axi_awid(awid),
        .s_axi_awaddr(awaddr),
        .s_axi_awlen(awlen),
        .s_axi_awburst(awburst),
        .s_axi_awvalid(awvalid),
        .s_axi_awready(awready),
        .s_axi_wdata(wdata),
        .s_axi_wstrb(wstrb),
        .s_axi_wlast(wlast),
        .s_axi_wvalid(wvalid),
        .s_axi_wready(wready),
        .s_axi_bid(bid),
        .s_axi_bresp(bresp),
        .s_axi_bvalid(bvalid),
        .s_axi_bready(bready),
        .s_axi_arid(arid),
        .s_axi_araddr(araddr),
        .s_axi_arlen(arlen),
        .s_axi_arburst(arburst),
        .s_axi_arvalid(arvalid),
        .s_axi_arready(arready),
        .s_axi_rid(rid),
        .s_axi_rdata(rdata),
        .s_axi_rresp(rresp),
        .s_axi_rlast(rlast),
        .s_axi_rvalid(rvalid),
        .s_axi_rready(rready),
        .sw(sw),
        .btns(btns),
        .leds(leds),
        .irq(irq)
    );

    always #5 aclk = ~aclk;

    task axi_read_single(
        input  [11:0] id,
        input  [31:0] addr,
        output [31:0] data_out
    );
        begin
            @(posedge aclk);
            arid    <= id;
            araddr  <= addr;
            arlen   <= 4'd0;
            arburst <= 2'b01;
            arvalid <= 1'b1;
            while (!arready) @(posedge aclk);
            @(posedge aclk);
            arvalid <= 1'b0;
            while (!rvalid) @(posedge aclk);
            if (rid !== id) $fatal(1, "RID mismatch: got %h expected %h", rid, id);
            if (rlast !== 1'b1) $fatal(1, "RLAST not asserted on single read");
            if (rresp !== 2'b00) $fatal(1, "RRESP error: %b", rresp);
            data_out = rdata;
            @(posedge aclk);
        end
    endtask

    task axi_write_single(
        input [11:0] id,
        input [31:0] addr,
        input [31:0] data_in,
        input [3:0]  strb_in,
        input [1:0]  skew_mode // 0=same cycle, 1=AW first, 2=W first
    );
        begin
            @(posedge aclk);
            awid    <= id;
            awaddr  <= addr;
            awlen   <= 4'd0;
            awburst <= 2'b01;
            wdata   <= data_in;
            wstrb   <= strb_in;
            wlast   <= 1'b1;
            if (skew_mode == 2'd0) begin
                awvalid <= 1'b1;
                wvalid  <= 1'b1;
                @(posedge aclk);
                awvalid <= 1'b0;
                wvalid  <= 1'b0;
            end else if (skew_mode == 2'd1) begin
                awvalid <= 1'b1;
                @(posedge aclk);
                awvalid <= 1'b0;
                @(posedge aclk);
                wvalid  <= 1'b1;
                @(posedge aclk);
                wvalid  <= 1'b0;
            end else begin
                wvalid  <= 1'b1;
                @(posedge aclk);
                wvalid  <= 1'b0;
                @(posedge aclk);
                awvalid <= 1'b1;
                @(posedge aclk);
                awvalid <= 1'b0;
            end
            while (!bvalid) @(posedge aclk);
            if (bid !== id) $fatal(1, "BID mismatch: got %h expected %h", bid, id);
            if (bresp !== 2'b00) $fatal(1, "BRESP error: %b", bresp);
            @(posedge aclk);
        end
    endtask

    reg [31:0] val, val2;

    initial begin
        repeat (3) @(posedge aclk);
        aresetn <= 1'b1;
        repeat (3) @(posedge aclk);

        // 1. Check ID_REG == "PYN1"
        axi_read_single(12'h1A3, 32'h4000_0000, val);
        if (val !== 32'h5059_4E31) $fatal(1, "ID_REG mismatch: %h", val);

        // 2. Check free-running COUNT_REG advances
        axi_read_single(12'h055, 32'h4000_000C, val);
        axi_read_single(12'h056, 32'h4000_000C, val2);
        if (val2 <= val) $fatal(1, "COUNT_REG did not increment: %0d -> %0d", val, val2);

        // 3. Test SCRATCH_REG with same-cycle, AW-first, and W-first + WSTRB
        axi_write_single(12'h222, 32'h4000_0010, 32'hDEAD_BEEF, 4'hF, 2'd0);
        axi_read_single(12'h223, 32'h4000_0010, val);
        if (val !== 32'hDEAD_BEEF) $fatal(1, "SCRATCH same-cycle mismatch: %h", val);

        axi_write_single(12'h333, 32'h4000_0010, 32'h0000_CAFE, 4'b0011, 2'd1);
        axi_read_single(12'h334, 32'h4000_0010, val);
        if (val !== 32'hDEAD_CAFE) $fatal(1, "SCRATCH AW-first WSTRB mismatch: %h", val);

        // 4. Test CTRL_REG software LED override (W-first) + STATUS_REG sw/btns readback
        axi_write_single(12'h444, 32'h4000_0004, 32'h0000_00FA, 4'hF, 2'd2);
        #1;
        if (leds !== 4'b1010) $fatal(1, "LED override mismatch: %b", leds);
        axi_read_single(12'h445, 32'h4000_0008, val);
        if (val[9:0] !== {4'b0101, 2'b10, 4'b1010})
            $fatal(1, "STATUS_REG mismatch: %h", val);

        // 5. Test 2-beat INCR burst read (0x00 ID_REG, 0x04 CTRL_REG)
        @(posedge aclk);
        arid    <= 12'h777;
        araddr  <= 32'h4000_0000;
        arlen   <= 4'd1;
        arburst <= 2'b01;
        arvalid <= 1'b1;
        while (!arready) @(posedge aclk);
        @(posedge aclk);
        arvalid <= 1'b0;
        while (!rvalid) @(posedge aclk);
        if (rdata !== 32'h5059_4E31 || rlast !== 1'b0 || rid !== 12'h777)
            $fatal(1, "Burst beat 0 mismatch: data=%h rlast=%b rid=%h", rdata, rlast, rid);
        @(posedge aclk);
        while (!rvalid) @(posedge aclk);
        if (rdata !== 32'h0000_00FA || rlast !== 1'b1 || rid !== 12'h777)
            $fatal(1, "Burst beat 1 mismatch: data=%h rlast=%b rid=%h", rdata, rlast, rid);
        @(posedge aclk);

        // 6. Test 2-beat INCR burst write (0x04 CTRL_REG = 0xF5, 0x08 RO ignored) + WRAP read
        @(posedge aclk);
        awid    <= 12'h888;
        awaddr  <= 32'h4000_0004;
        awlen   <= 4'd1;
        awburst <= 2'b01;
        awvalid <= 1'b1;
        wdata   <= 32'h0000_00F5;
        wstrb   <= 4'hF;
        wlast   <= 1'b0;
        wvalid  <= 1'b1;
        @(posedge aclk);
        awvalid <= 1'b0;
        wdata   <= 32'hAAAA_5555;
        wlast   <= 1'b1;
        @(posedge aclk);
        wvalid  <= 1'b0;
        while (!bvalid) @(posedge aclk);
        if (bid !== 12'h888 || bresp !== 2'b00)
            $fatal(1, "Burst write response mismatch: bid=%h bresp=%b", bid, bresp);
        @(posedge aclk);
        if (leds !== 4'b0101) $fatal(1, "Burst write CTRL_REG LED mismatch: %b", leds);

        // 2-beat WRAP burst read starting at 0x04 wraps back to 0x00
        @(posedge aclk);
        arid    <= 12'h889;
        araddr  <= 32'h4000_0004;
        arlen   <= 4'd1;
        arburst <= 2'b10; // WRAP
        arvalid <= 1'b1;
        while (!arready) @(posedge aclk);
        @(posedge aclk);
        arvalid <= 1'b0;
        while (!rvalid) @(posedge aclk);
        if (rdata !== 32'h0000_00F5 || rlast !== 1'b0 || rresp !== 2'b00)
            $fatal(1, "WRAP beat 0 mismatch: data=%h rlast=%b rresp=%b", rdata, rlast, rresp);
        @(posedge aclk);
        while (!rvalid) @(posedge aclk);
        if (rdata !== 32'h5059_4E31 || rlast !== 1'b1 || rresp !== 2'b00)
            $fatal(1, "WRAP beat 1 mismatch: data=%h rlast=%b rresp=%b", rdata, rlast, rresp);
        @(posedge aclk);

        // 7. Test out-of-window DECERR (outside 4 KiB 0x4000_0000..0x4000_0FFF)
        @(posedge aclk);
        awid    <= 12'h999;
        awaddr  <= 32'h4000_1004;
        awlen   <= 4'd0;
        awburst <= 2'b01;
        awvalid <= 1'b1;
        wdata   <= 32'h0000_00FF;
        wstrb   <= 4'hF;
        wlast   <= 1'b1;
        wvalid  <= 1'b1;
        @(posedge aclk);
        awvalid <= 1'b0;
        wvalid  <= 1'b0;
        while (!bvalid) @(posedge aclk);
        if (bid !== 12'h999 || bresp !== 2'b11)
            $fatal(1, "Expected DECERR on out-of-window write, got bid=%h bresp=%b", bid, bresp);
        @(posedge aclk);
        if (leds !== 4'b0101) $fatal(1, "Out-of-window write mutated CTRL_REG!");

        @(posedge aclk);
        arid    <= 12'h99A;
        araddr  <= 32'h4000_1000;
        arlen   <= 4'd0;
        arburst <= 2'b01;
        arvalid <= 1'b1;
        while (!arready) @(posedge aclk);
        @(posedge aclk);
        arvalid <= 1'b0;
        while (!rvalid) @(posedge aclk);
        if (rid !== 12'h99A || rresp !== 2'b11 || rlast !== 1'b1)
            $fatal(1, "Expected DECERR on out-of-window read, got rid=%h rresp=%b", rid, rresp);
        @(posedge aclk);

        // 8. Test PL->PS IRQ_F2P: initial quiet state, bounce rejection, debounced edge, W1C, and SW_TRIG
        if (irq !== 1'b0) $fatal(1, "IRQ asserted unexpectedly after reset");
        axi_read_single(12'hA00, 32'h4000_0018, val);
        if (val !== 32'h0000_0000) $fatal(1, "Initial IRQ_STAT non-zero: %h", val);

        // Enable all 7 interrupt sources (SW[1:0], BTN[3:0], SW_TRIG)
        axi_write_single(12'hA01, 32'h4000_0014, 32'h0000_007F, 4'hF, 2'd0);
        if (irq !== 1'b0) $fatal(1, "IRQ asserted with empty IRQ_STAT");

        // Short 2-cycle contact bounce (< DEBOUNCE_CYCLES=4) on btns[1] must be rejected
        btns[1] <= 1'b1;
        repeat (2) @(posedge aclk);
        btns[1] <= 1'b0;
        repeat (8) @(posedge aclk);
        if (irq !== 1'b0) $fatal(1, "Glitch (< DEBOUNCE_CYCLES) falsely triggered IRQ");

        // Valid sustained press on btns[1] (bit 3 of IRQ_STAT) and toggle on sw[0] (bit 0)
        btns[1] <= 1'b1;
        sw[0]   <= 1'b1;
        repeat (8) @(posedge aclk);
        if (irq !== 1'b1) $fatal(1, "Debounced BTN1 + SW0 edges did not assert IRQ");
        axi_read_single(12'hA02, 32'h4000_0018, val);
        if (val !== 32'h0000_0009) $fatal(1, "Expected IRQ_STAT=0x09 (BTN1|SW0), got %h", val);

        // Partial W1C clear of SW0 (0x01) must leave BTN1 (0x08) pending and keep IRQ high
        axi_write_single(12'hA03, 32'h4000_0018, 32'h0000_0001, 4'h1, 2'd0);
        repeat (2) @(posedge aclk);
        if (irq !== 1'b1) $fatal(1, "IRQ dropped while BTN1 still pending");
        axi_read_single(12'hA04, 32'h4000_0018, val);
        if (val !== 32'h0000_0008) $fatal(1, "Expected IRQ_STAT=0x08 after partial W1C, got %h", val);

        // Clear remaining BTN1 (0x08) -> IRQ must deassert cleanly
        axi_write_single(12'hA05, 32'h4000_0018, 32'h0000_0008, 4'h1, 2'd0);
        repeat (2) @(posedge aclk);
        if (irq !== 1'b0) $fatal(1, "IRQ did not deassert after full W1C clear");

        // Software self-test trigger via IRQ_TRIG_REG (bit 6 = 0x40) + mask gating check
        axi_write_single(12'hA06, 32'h4000_001C, 32'h0000_0040, 4'h1, 2'd0);
        repeat (2) @(posedge aclk);
        if (irq !== 1'b1) $fatal(1, "IRQ_TRIG_REG did not assert IRQ");
        axi_write_single(12'hA07, 32'h4000_0014, 32'h0000_0000, 4'h1, 2'd0);
        repeat (2) @(posedge aclk);
        if (irq !== 1'b0) $fatal(1, "Disabling IRQ_EN did not gate IRQ line");
        axi_write_single(12'hA08, 32'h4000_0018, 32'h0000_0040, 4'h1, 2'd0);
        axi_read_single(12'hA09, 32'h4000_0018, val);
        if (val !== 32'h0000_0000) $fatal(1, "Expected IRQ_STAT=0 after W1C, got %h", val);

        $display("PASS: axi_led_ctrl AXI3 + debounce + IRQ_F2P W1C/trigger verified");
        $finish;
    end
endmodule

`default_nettype wire
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-bsp/fpga/files/bit2zynqbin.py" <<'PYNQ_MAINLINE_EOF'
#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Extract Xilinx 7-series .bit 'e' payload and 32-bit byte-swap for zynq-fpga."""

import hashlib
import struct
import sys


def extract_bit_e_payload(data: bytes) -> bytes:
    pos = 0
    hdr_len = struct.unpack_from(">H", data, pos)[0]
    pos += 2 + hdr_len
    pos += 2  # skip format version word (0x0001)
    while pos < len(data):
        key = chr(data[pos])
        pos += 1
        if key == "e":
            plen = struct.unpack_from(">I", data, pos)[0]
            pos += 4
            if pos + plen != len(data):
                raise ValueError(f"Unexpected trailing bytes: {len(data) - (pos + plen)}")
            return data[pos : pos + plen]
        flen = struct.unpack_from(">H", data, pos)[0]
        pos += 2 + flen
    raise ValueError("Missing 'e' bitstream payload field")


def main() -> int:
    if len(sys.argv) != 5:
        print(
            "Usage: bit2zynqbin.py INPUT.bit OUTPUT.bin EXPECTED_RAW_SHA256 EXPECTED_BIN_SHA256",
            file=sys.stderr,
        )
        return 2

    in_bit, out_bin, exp_raw, exp_bin = sys.argv[1:]
    with open(in_bit, "rb") as f:
        raw = extract_bit_e_payload(f.read())

    if len(raw) % 4 != 0:
        raise ValueError(f"Payload length {len(raw)} is not 32-bit word aligned")

    raw_sha = hashlib.sha256(raw).hexdigest()
    if raw_sha != exp_raw:
        raise ValueError(f"Raw payload SHA-256 mismatch: {raw_sha} != {exp_raw}")

    swapped = bytearray(len(raw))
    swapped[0::4] = raw[3::4]
    swapped[1::4] = raw[2::4]
    swapped[2::4] = raw[1::4]
    swapped[3::4] = raw[0::4]

    if b"\x66\x55\x99\xaa" not in swapped[:128]:
        raise ValueError("Swapped sync word 66 55 99 aa not found in header window")

    bin_sha = hashlib.sha256(swapped).hexdigest()
    if bin_sha != exp_bin:
        raise ValueError(f"Swapped .bin SHA-256 mismatch: {bin_sha} != {exp_bin}")

    with open(out_bin, "wb") as f:
        f.write(swapped)
    return 0


if __name__ == "__main__":
    sys.exit(main())
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-bsp/fpga/files/main.v" <<'PYNQ_MAINLINE_EOF'
// SPDX-License-Identifier: MIT
`default_nettype none

module main (
    input  wire [1:0] sw,
    input  wire [3:0] btns,
    output wire [3:0] leds
);
    wire [3:0] fclk_unbuf;
    wire [3:0] fclk_resetn;
    wire       axi_clk;

    BUFG fclk0_bufg (
        .I(fclk_unbuf[0]),
        .O(axi_clk)
    );

    wire        gp0_aresetn;
    wire [11:0] gp0_awid;
    wire [31:0] gp0_awaddr;
    wire [3:0]  gp0_awlen;
    wire [1:0]  gp0_awburst;
    wire        gp0_awvalid;
    wire        gp0_awready;

    wire [31:0] gp0_wdata;
    wire [3:0]  gp0_wstrb;
    wire        gp0_wlast;
    wire        gp0_wvalid;
    wire        gp0_wready;

    wire [11:0] gp0_bid;
    wire [1:0]  gp0_bresp;
    wire        gp0_bvalid;
    wire        gp0_bready;

    wire [11:0] gp0_arid;
    wire [31:0] gp0_araddr;
    wire [3:0]  gp0_arlen;
    wire [1:0]  gp0_arburst;
    wire        gp0_arvalid;
    wire        gp0_arready;

    wire [11:0] gp0_rid;
    wire [31:0] gp0_rdata;
    wire [1:0]  gp0_rresp;
    wire        gp0_rlast;
    wire        gp0_rvalid;
    wire        gp0_rready;

    wire       pl_irq_f2p0;

    // Synchronize active-low reset deassertion to axi_clk
    reg [1:0] rstn_sync = 2'b00;
    wire raw_rstn = fclk_resetn[0] & gp0_aresetn;
    always @(posedge axi_clk or negedge raw_rstn) begin
        if (!raw_rstn)
            rstn_sync <= 2'b00;
        else
            rstn_sync <= {rstn_sync[0], 1'b1};
    end

    axi_led_ctrl #(
        .ID_WIDTH(12),
        .BLINK_BIT(26),
        .DEBOUNCE_CYCLES(100000)
    ) u_axi_led_ctrl (
        .aclk(axi_clk),
        .aresetn(rstn_sync[1]),

        .s_axi_awid(gp0_awid),
        .s_axi_awaddr(gp0_awaddr),
        .s_axi_awlen(gp0_awlen),
        .s_axi_awburst(gp0_awburst),
        .s_axi_awvalid(gp0_awvalid),
        .s_axi_awready(gp0_awready),

        .s_axi_wdata(gp0_wdata),
        .s_axi_wstrb(gp0_wstrb),
        .s_axi_wlast(gp0_wlast),
        .s_axi_wvalid(gp0_wvalid),
        .s_axi_wready(gp0_wready),

        .s_axi_bid(gp0_bid),
        .s_axi_bresp(gp0_bresp),
        .s_axi_bvalid(gp0_bvalid),
        .s_axi_bready(gp0_bready),

        .s_axi_arid(gp0_arid),
        .s_axi_araddr(gp0_araddr),
        .s_axi_arlen(gp0_arlen),
        .s_axi_arburst(gp0_arburst),
        .s_axi_arvalid(gp0_arvalid),
        .s_axi_arready(gp0_arready),

        .s_axi_rid(gp0_rid),
        .s_axi_rdata(gp0_rdata),
        .s_axi_rresp(gp0_rresp),
        .s_axi_rlast(gp0_rlast),
        .s_axi_rvalid(gp0_rvalid),
        .s_axi_rready(gp0_rready),

        .sw(sw),
        .btns(btns),
        .leds(leds),
        .irq(pl_irq_f2p0)
    );

    /*
     * Instantiate the Zynq-7000 PS7 hard macro (Yosys share/yosys/xilinx/cells_xtra.v)
     * with explicit zero tie-offs on all unused PS7 inputs (including IRQF2P[19:1] so
     * inverted nFIQ/nIRQ lines [19:16] remain inactive) and IRQF2P[0] driven by
     * pl_irq_f2p0 -> GIC ID 61 (GIC_SPI 29, level-high) (325/325 PS7 inputs driven).
     */
    (* keep *) PS7 ps7_i (
        .FCLKCLK(fclk_unbuf),
        .FCLKRESETN(fclk_resetn),
        .MAXIGP0ARESETN(gp0_aresetn),
        .MAXIGP0AWID(gp0_awid),
        .MAXIGP0AWADDR(gp0_awaddr),
        .MAXIGP0AWLEN(gp0_awlen),
        .MAXIGP0AWBURST(gp0_awburst),
        .MAXIGP0AWVALID(gp0_awvalid),
        .MAXIGP0WDATA(gp0_wdata),
        .MAXIGP0WSTRB(gp0_wstrb),
        .MAXIGP0WLAST(gp0_wlast),
        .MAXIGP0WVALID(gp0_wvalid),
        .MAXIGP0BREADY(gp0_bready),
        .MAXIGP0ARID(gp0_arid),
        .MAXIGP0ARADDR(gp0_araddr),
        .MAXIGP0ARLEN(gp0_arlen),
        .MAXIGP0ARBURST(gp0_arburst),
        .MAXIGP0ARVALID(gp0_arvalid),
        .MAXIGP0RREADY(gp0_rready),
        .MAXIGP0ACLK(axi_clk),
        .MAXIGP0AWREADY(gp0_awready),
        .MAXIGP0WREADY(gp0_wready),
        .MAXIGP0BID(gp0_bid),
        .MAXIGP0BRESP(gp0_bresp),
        .MAXIGP0BVALID(gp0_bvalid),
        .MAXIGP0ARREADY(gp0_arready),
        .MAXIGP0RID(gp0_rid),
        .MAXIGP0RDATA(gp0_rdata),
        .MAXIGP0RRESP(gp0_rresp),
        .MAXIGP0RLAST(gp0_rlast),
        .MAXIGP0RVALID(gp0_rvalid),
        .DDRARB(4'b0),
        .DMA0ACLK(1'b0),
        .DMA0DAREADY(1'b0),
        .DMA0DRLAST(1'b0),
        .DMA0DRTYPE(2'b0),
        .DMA0DRVALID(1'b0),
        .DMA1ACLK(1'b0),
        .DMA1DAREADY(1'b0),
        .DMA1DRLAST(1'b0),
        .DMA1DRTYPE(2'b0),
        .DMA1DRVALID(1'b0),
        .DMA2ACLK(1'b0),
        .DMA2DAREADY(1'b0),
        .DMA2DRLAST(1'b0),
        .DMA2DRTYPE(2'b0),
        .DMA2DRVALID(1'b0),
        .DMA3ACLK(1'b0),
        .DMA3DAREADY(1'b0),
        .DMA3DRLAST(1'b0),
        .DMA3DRTYPE(2'b0),
        .DMA3DRVALID(1'b0),
        .EMIOCAN0PHYRX(1'b0),
        .EMIOCAN1PHYRX(1'b0),
        .EMIOENET0EXTINTIN(1'b0),
        .EMIOENET0GMIICOL(1'b0),
        .EMIOENET0GMIICRS(1'b0),
        .EMIOENET0GMIIRXCLK(1'b0),
        .EMIOENET0GMIIRXD(8'b0),
        .EMIOENET0GMIIRXDV(1'b0),
        .EMIOENET0GMIIRXER(1'b0),
        .EMIOENET0GMIITXCLK(1'b0),
        .EMIOENET0MDIOI(1'b0),
        .EMIOENET1EXTINTIN(1'b0),
        .EMIOENET1GMIICOL(1'b0),
        .EMIOENET1GMIICRS(1'b0),
        .EMIOENET1GMIIRXCLK(1'b0),
        .EMIOENET1GMIIRXD(8'b0),
        .EMIOENET1GMIIRXDV(1'b0),
        .EMIOENET1GMIIRXER(1'b0),
        .EMIOENET1GMIITXCLK(1'b0),
        .EMIOENET1MDIOI(1'b0),
        .EMIOGPIOI(64'b0),
        .EMIOI2C0SCLI(1'b0),
        .EMIOI2C0SDAI(1'b0),
        .EMIOI2C1SCLI(1'b0),
        .EMIOI2C1SDAI(1'b0),
        .EMIOPJTAGTCK(1'b0),
        .EMIOPJTAGTDI(1'b0),
        .EMIOPJTAGTMS(1'b0),
        .EMIOSDIO0CDN(1'b0),
        .EMIOSDIO0CLKFB(1'b0),
        .EMIOSDIO0CMDI(1'b0),
        .EMIOSDIO0DATAI(4'b0),
        .EMIOSDIO0WP(1'b0),
        .EMIOSDIO1CDN(1'b0),
        .EMIOSDIO1CLKFB(1'b0),
        .EMIOSDIO1CMDI(1'b0),
        .EMIOSDIO1DATAI(4'b0),
        .EMIOSDIO1WP(1'b0),
        .EMIOSPI0MI(1'b0),
        .EMIOSPI0SCLKI(1'b0),
        .EMIOSPI0SI(1'b0),
        .EMIOSPI0SSIN(1'b0),
        .EMIOSPI1MI(1'b0),
        .EMIOSPI1SCLKI(1'b0),
        .EMIOSPI1SI(1'b0),
        .EMIOSPI1SSIN(1'b0),
        .EMIOSRAMINTIN(1'b0),
        .EMIOTRACECLK(1'b0),
        .EMIOTTC0CLKI(3'b0),
        .EMIOTTC1CLKI(3'b0),
        .EMIOUART0CTSN(1'b0),
        .EMIOUART0DCDN(1'b0),
        .EMIOUART0DSRN(1'b0),
        .EMIOUART0RIN(1'b0),
        .EMIOUART0RX(1'b0),
        .EMIOUART1CTSN(1'b0),
        .EMIOUART1DCDN(1'b0),
        .EMIOUART1DSRN(1'b0),
        .EMIOUART1RIN(1'b0),
        .EMIOUART1RX(1'b0),
        .EMIOUSB0VBUSPWRFAULT(1'b0),
        .EMIOUSB1VBUSPWRFAULT(1'b0),
        .EMIOWDTCLKI(1'b0),
        .EVENTEVENTI(1'b0),
        .FCLKCLKTRIGN(4'b0),
        .FPGAIDLEN(1'b0),
        .FTMDTRACEINATID(4'b0),
        .FTMDTRACEINCLOCK(1'b0),
        .FTMDTRACEINDATA(32'b0),
        .FTMDTRACEINVALID(1'b0),
        .FTMTF2PDEBUG(32'b0),
        .FTMTF2PTRIG(4'b0),
        .FTMTP2FTRIGACK(4'b0),
        .IRQF2P({19'b0, pl_irq_f2p0}),
        .MAXIGP1ACLK(1'b0),
        .MAXIGP1ARREADY(1'b0),
        .MAXIGP1AWREADY(1'b0),
        .MAXIGP1BID(12'b0),
        .MAXIGP1BRESP(2'b0),
        .MAXIGP1BVALID(1'b0),
        .MAXIGP1RDATA(32'b0),
        .MAXIGP1RID(12'b0),
        .MAXIGP1RLAST(1'b0),
        .MAXIGP1RRESP(2'b0),
        .MAXIGP1RVALID(1'b0),
        .MAXIGP1WREADY(1'b0),
        .SAXIACPACLK(1'b0),
        .SAXIACPARADDR(32'b0),
        .SAXIACPARBURST(2'b0),
        .SAXIACPARCACHE(4'b0),
        .SAXIACPARID(3'b0),
        .SAXIACPARLEN(4'b0),
        .SAXIACPARLOCK(2'b0),
        .SAXIACPARPROT(3'b0),
        .SAXIACPARQOS(4'b0),
        .SAXIACPARSIZE(2'b0),
        .SAXIACPARUSER(5'b0),
        .SAXIACPARVALID(1'b0),
        .SAXIACPAWADDR(32'b0),
        .SAXIACPAWBURST(2'b0),
        .SAXIACPAWCACHE(4'b0),
        .SAXIACPAWID(3'b0),
        .SAXIACPAWLEN(4'b0),
        .SAXIACPAWLOCK(2'b0),
        .SAXIACPAWPROT(3'b0),
        .SAXIACPAWQOS(4'b0),
        .SAXIACPAWSIZE(2'b0),
        .SAXIACPAWUSER(5'b0),
        .SAXIACPAWVALID(1'b0),
        .SAXIACPBREADY(1'b0),
        .SAXIACPRREADY(1'b0),
        .SAXIACPWDATA(64'b0),
        .SAXIACPWID(3'b0),
        .SAXIACPWLAST(1'b0),
        .SAXIACPWSTRB(8'b0),
        .SAXIACPWVALID(1'b0),
        .SAXIGP0ACLK(1'b0),
        .SAXIGP0ARADDR(32'b0),
        .SAXIGP0ARBURST(2'b0),
        .SAXIGP0ARCACHE(4'b0),
        .SAXIGP0ARID(6'b0),
        .SAXIGP0ARLEN(4'b0),
        .SAXIGP0ARLOCK(2'b0),
        .SAXIGP0ARPROT(3'b0),
        .SAXIGP0ARQOS(4'b0),
        .SAXIGP0ARSIZE(2'b0),
        .SAXIGP0ARVALID(1'b0),
        .SAXIGP0AWADDR(32'b0),
        .SAXIGP0AWBURST(2'b0),
        .SAXIGP0AWCACHE(4'b0),
        .SAXIGP0AWID(6'b0),
        .SAXIGP0AWLEN(4'b0),
        .SAXIGP0AWLOCK(2'b0),
        .SAXIGP0AWPROT(3'b0),
        .SAXIGP0AWQOS(4'b0),
        .SAXIGP0AWSIZE(2'b0),
        .SAXIGP0AWVALID(1'b0),
        .SAXIGP0BREADY(1'b0),
        .SAXIGP0RREADY(1'b0),
        .SAXIGP0WDATA(32'b0),
        .SAXIGP0WID(6'b0),
        .SAXIGP0WLAST(1'b0),
        .SAXIGP0WSTRB(4'b0),
        .SAXIGP0WVALID(1'b0),
        .SAXIGP1ACLK(1'b0),
        .SAXIGP1ARADDR(32'b0),
        .SAXIGP1ARBURST(2'b0),
        .SAXIGP1ARCACHE(4'b0),
        .SAXIGP1ARID(6'b0),
        .SAXIGP1ARLEN(4'b0),
        .SAXIGP1ARLOCK(2'b0),
        .SAXIGP1ARPROT(3'b0),
        .SAXIGP1ARQOS(4'b0),
        .SAXIGP1ARSIZE(2'b0),
        .SAXIGP1ARVALID(1'b0),
        .SAXIGP1AWADDR(32'b0),
        .SAXIGP1AWBURST(2'b0),
        .SAXIGP1AWCACHE(4'b0),
        .SAXIGP1AWID(6'b0),
        .SAXIGP1AWLEN(4'b0),
        .SAXIGP1AWLOCK(2'b0),
        .SAXIGP1AWPROT(3'b0),
        .SAXIGP1AWQOS(4'b0),
        .SAXIGP1AWSIZE(2'b0),
        .SAXIGP1AWVALID(1'b0),
        .SAXIGP1BREADY(1'b0),
        .SAXIGP1RREADY(1'b0),
        .SAXIGP1WDATA(32'b0),
        .SAXIGP1WID(6'b0),
        .SAXIGP1WLAST(1'b0),
        .SAXIGP1WSTRB(4'b0),
        .SAXIGP1WVALID(1'b0),
        .SAXIHP0ACLK(1'b0),
        .SAXIHP0ARADDR(32'b0),
        .SAXIHP0ARBURST(2'b0),
        .SAXIHP0ARCACHE(4'b0),
        .SAXIHP0ARID(6'b0),
        .SAXIHP0ARLEN(4'b0),
        .SAXIHP0ARLOCK(2'b0),
        .SAXIHP0ARPROT(3'b0),
        .SAXIHP0ARQOS(4'b0),
        .SAXIHP0ARSIZE(2'b0),
        .SAXIHP0ARVALID(1'b0),
        .SAXIHP0AWADDR(32'b0),
        .SAXIHP0AWBURST(2'b0),
        .SAXIHP0AWCACHE(4'b0),
        .SAXIHP0AWID(6'b0),
        .SAXIHP0AWLEN(4'b0),
        .SAXIHP0AWLOCK(2'b0),
        .SAXIHP0AWPROT(3'b0),
        .SAXIHP0AWQOS(4'b0),
        .SAXIHP0AWSIZE(2'b0),
        .SAXIHP0AWVALID(1'b0),
        .SAXIHP0BREADY(1'b0),
        .SAXIHP0RDISSUECAP1EN(1'b0),
        .SAXIHP0RREADY(1'b0),
        .SAXIHP0WDATA(64'b0),
        .SAXIHP0WID(6'b0),
        .SAXIHP0WLAST(1'b0),
        .SAXIHP0WRISSUECAP1EN(1'b0),
        .SAXIHP0WSTRB(8'b0),
        .SAXIHP0WVALID(1'b0),
        .SAXIHP1ACLK(1'b0),
        .SAXIHP1ARADDR(32'b0),
        .SAXIHP1ARBURST(2'b0),
        .SAXIHP1ARCACHE(4'b0),
        .SAXIHP1ARID(6'b0),
        .SAXIHP1ARLEN(4'b0),
        .SAXIHP1ARLOCK(2'b0),
        .SAXIHP1ARPROT(3'b0),
        .SAXIHP1ARQOS(4'b0),
        .SAXIHP1ARSIZE(2'b0),
        .SAXIHP1ARVALID(1'b0),
        .SAXIHP1AWADDR(32'b0),
        .SAXIHP1AWBURST(2'b0),
        .SAXIHP1AWCACHE(4'b0),
        .SAXIHP1AWID(6'b0),
        .SAXIHP1AWLEN(4'b0),
        .SAXIHP1AWLOCK(2'b0),
        .SAXIHP1AWPROT(3'b0),
        .SAXIHP1AWQOS(4'b0),
        .SAXIHP1AWSIZE(2'b0),
        .SAXIHP1AWVALID(1'b0),
        .SAXIHP1BREADY(1'b0),
        .SAXIHP1RDISSUECAP1EN(1'b0),
        .SAXIHP1RREADY(1'b0),
        .SAXIHP1WDATA(64'b0),
        .SAXIHP1WID(6'b0),
        .SAXIHP1WLAST(1'b0),
        .SAXIHP1WRISSUECAP1EN(1'b0),
        .SAXIHP1WSTRB(8'b0),
        .SAXIHP1WVALID(1'b0),
        .SAXIHP2ACLK(1'b0),
        .SAXIHP2ARADDR(32'b0),
        .SAXIHP2ARBURST(2'b0),
        .SAXIHP2ARCACHE(4'b0),
        .SAXIHP2ARID(6'b0),
        .SAXIHP2ARLEN(4'b0),
        .SAXIHP2ARLOCK(2'b0),
        .SAXIHP2ARPROT(3'b0),
        .SAXIHP2ARQOS(4'b0),
        .SAXIHP2ARSIZE(2'b0),
        .SAXIHP2ARVALID(1'b0),
        .SAXIHP2AWADDR(32'b0),
        .SAXIHP2AWBURST(2'b0),
        .SAXIHP2AWCACHE(4'b0),
        .SAXIHP2AWID(6'b0),
        .SAXIHP2AWLEN(4'b0),
        .SAXIHP2AWLOCK(2'b0),
        .SAXIHP2AWPROT(3'b0),
        .SAXIHP2AWQOS(4'b0),
        .SAXIHP2AWSIZE(2'b0),
        .SAXIHP2AWVALID(1'b0),
        .SAXIHP2BREADY(1'b0),
        .SAXIHP2RDISSUECAP1EN(1'b0),
        .SAXIHP2RREADY(1'b0),
        .SAXIHP2WDATA(64'b0),
        .SAXIHP2WID(6'b0),
        .SAXIHP2WLAST(1'b0),
        .SAXIHP2WRISSUECAP1EN(1'b0),
        .SAXIHP2WSTRB(8'b0),
        .SAXIHP2WVALID(1'b0),
        .SAXIHP3ACLK(1'b0),
        .SAXIHP3ARADDR(32'b0),
        .SAXIHP3ARBURST(2'b0),
        .SAXIHP3ARCACHE(4'b0),
        .SAXIHP3ARID(6'b0),
        .SAXIHP3ARLEN(4'b0),
        .SAXIHP3ARLOCK(2'b0),
        .SAXIHP3ARPROT(3'b0),
        .SAXIHP3ARQOS(4'b0),
        .SAXIHP3ARSIZE(2'b0),
        .SAXIHP3ARVALID(1'b0),
        .SAXIHP3AWADDR(32'b0),
        .SAXIHP3AWBURST(2'b0),
        .SAXIHP3AWCACHE(4'b0),
        .SAXIHP3AWID(6'b0),
        .SAXIHP3AWLEN(4'b0),
        .SAXIHP3AWLOCK(2'b0),
        .SAXIHP3AWPROT(3'b0),
        .SAXIHP3AWQOS(4'b0),
        .SAXIHP3AWSIZE(2'b0),
        .SAXIHP3AWVALID(1'b0),
        .SAXIHP3BREADY(1'b0),
        .SAXIHP3RDISSUECAP1EN(1'b0),
        .SAXIHP3RREADY(1'b0),
        .SAXIHP3WDATA(64'b0),
        .SAXIHP3WID(6'b0),
        .SAXIHP3WLAST(1'b0),
        .SAXIHP3WRISSUECAP1EN(1'b0),
        .SAXIHP3WSTRB(8'b0),
        .SAXIHP3WVALID(1'b0)
    );
endmodule

`default_nettype wire
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-bsp/fpga/files/pynq-z1.xdc" <<'PYNQ_MAINLINE_EOF'
set_property -dict { PACKAGE_PIN R14 IOSTANDARD LVCMOS33 } [get_ports {leds[0]}]
set_property -dict { PACKAGE_PIN P14 IOSTANDARD LVCMOS33 } [get_ports {leds[1]}]
set_property -dict { PACKAGE_PIN N16 IOSTANDARD LVCMOS33 } [get_ports {leds[2]}]
set_property -dict { PACKAGE_PIN M14 IOSTANDARD LVCMOS33 } [get_ports {leds[3]}]
set_property -dict { PACKAGE_PIN M20 IOSTANDARD LVCMOS33 } [get_ports {sw[0]}]
set_property -dict { PACKAGE_PIN M19 IOSTANDARD LVCMOS33 } [get_ports {sw[1]}]
set_property -dict { PACKAGE_PIN D19 IOSTANDARD LVCMOS33 } [get_ports {btns[0]}]
set_property -dict { PACKAGE_PIN D20 IOSTANDARD LVCMOS33 } [get_ports {btns[1]}]
set_property -dict { PACKAGE_PIN L20 IOSTANDARD LVCMOS33 } [get_ports {btns[2]}]
set_property -dict { PACKAGE_PIN L19 IOSTANDARD LVCMOS33 } [get_ports {btns[3]}]
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-bsp/fpga/pynq-z1-axi-led-fpga_1.0.bb" <<'PYNQ_MAINLINE_EOF'
SUMMARY = "OpenXC7 RTL synthesis and deterministic zynq-fpga firmware for PYNQ-Z1"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"
COMPATIBLE_MACHINE = "^pynq-z1$"
PACKAGE_ARCH = "${MACHINE_ARCH}"
INHIBIT_DEFAULT_DEPS = "1"

python () {
    if d.getVar("BUILD_ARCH") != "x86_64":
        raise bb.parse.SkipRecipe("Pinned OpenXC7 Linux x86_64 binary archives require an x86_64 build host")
}

SRC_URI = " \
    https://github.com/FPGAwars/tools-openxc7/releases/download/2026-09-24/apio-openxc7-linux-x86-64-20260924.tgz;name=openxc7;subdir=tools/openxc7 \
    https://github.com/FPGAwars/tools-openxc7/releases/download/2026-09-24/apio-xilinx-chipdb-xc7z020clg400-20260924.bin.tgz;name=chipdb;subdir=tools/chipdb \
    https://github.com/FPGAwars/tools-oss-cad-suite/releases/download/2026-09-15/apio-oss-cad-suite-linux-x86-64-20260915.tgz;name=osscad;subdir=tools/oss-cad-suite \
    file://axi_led_ctrl.v;subdir=rtl \
    file://main.v;subdir=rtl \
    file://pynq-z1.xdc;subdir=rtl \
    file://axi_led_ctrl_tb.v;subdir=rtl \
    file://bit2zynqbin.py;subdir=rtl \
"
SRC_URI[openxc7.sha256sum] = "45849f8d282cc0220f8f0ba39c43a11236b4ea3aceb75575cdc2ac75b165393e"
SRC_URI[chipdb.sha256sum] = "cbe3cf3a4e26a6d4911c6b88468eccb1bb75d4e0e8a7059edcc578b9be95357b"
SRC_URI[osscad.sha256sum] = "538eb0636adea1682bdf1b3e709e2fc5e41deb7595c742f86b43137a55fbcb6d"

S = "${WORKDIR}/rtl"
B = "${WORKDIR}/build"
SOURCE_DATE_EPOCH = "${SOURCE_DATE_EPOCH_FALLBACK}"

inherit deploy

PYNQ_AXI_LED_CHIPDB_SHA256 = "36fdf6659c87fa0e5958e1f417181fc3658440d51fd60f4b43b094a86c0b9492"
PYNQ_AXI_LED_RAW_SHA256 = "e85819ff5e43f06e07d8c520cd81788a0d490570e41da97508c391fb68f2b757"
PYNQ_AXI_LED_BIN_SHA256 = "cc840c36764d3262a927ef3f6fcfe91ae881e67212e87972d2ab83ab890e037f"

do_compile[dirs] = "${B}"
do_compile() {
    OPENXC7_DIR=$(dirname "$(dirname "$(find "${WORKDIR}/tools/openxc7" -path '*/bin/nextpnr-xilinx' | head -n 1)")")
    OSSCAD_DIR=$(dirname "$(dirname "$(find "${WORKDIR}/tools/oss-cad-suite" -path '*/bin/yosys' | head -n 1)")")
    CHIPDB_FILE=$(find "${WORKDIR}/tools/chipdb" -name 'xc7z020clg400.bin' | head -n 1)

    test -x "${OPENXC7_DIR}/bin/nextpnr-xilinx" || bbfatal "nextpnr-xilinx not found in unpacked openxc7"
    test -x "${OSSCAD_DIR}/bin/yosys" || bbfatal "yosys not found in unpacked oss-cad-suite"
    test -r "${CHIPDB_FILE}" || bbfatal "xc7z020clg400.bin not found in unpacked chipdb"
    echo "${PYNQ_AXI_LED_CHIPDB_SHA256}  ${CHIPDB_FILE}" | sha256sum -c -

    "${OSSCAD_DIR}/bin/iverilog" -g2012 -o "${B}/axi_led_ctrl_tb.out" \
        "${S}/axi_led_ctrl.v" "${S}/axi_led_ctrl_tb.v"
    "${OSSCAD_DIR}/bin/vvp" "${B}/axi_led_ctrl_tb.out"

    "${OSSCAD_DIR}/bin/yosys" \
        -p "synth_xilinx -arch xc7 -top main ; write_json ${B}/hardware.json" \
        -q -DSYNTHESIZE "${S}/axi_led_ctrl.v" "${S}/main.v"
    "${OPENXC7_DIR}/bin/nextpnr-xilinx" \
        --chipdb "${CHIPDB_FILE}" \
        --xdc "${S}/pynq-z1.xdc" \
        --json "${B}/hardware.json" \
        --fasm "${B}/hardware.fasm" \
        --report "${B}/hardware.pnr" \
        -q --freq 100
    "${OPENXC7_DIR}/bin/fasm2frames" \
        --part xc7z020clg400-1 \
        --db-root "${OPENXC7_DIR}/share/nextpnr/external/prjxray-db/zynq7" \
        "${B}/hardware.fasm" > "${B}/hardware.frames"
    "${OPENXC7_DIR}/bin/xc7frames2bit" \
        --part_file "${OPENXC7_DIR}/share/nextpnr/external/prjxray-db/zynq7/xc7z020clg400-1/part.yaml" \
        --part_name xc7z020clg400-1 \
        --frm_file "${B}/hardware.frames" \
        --output_file "${B}/hardware.bit"

    PYTHONDONTWRITEBYTECODE=1 python3 "${S}/bit2zynqbin.py" \
        "${B}/hardware.bit" \
        "${B}/pynq-z1-axi-led.bin" \
        "${PYNQ_AXI_LED_RAW_SHA256}" \
        "${PYNQ_AXI_LED_BIN_SHA256}"
}

do_install() {
    install -Dm 0644 ${B}/pynq-z1-axi-led.bin \
        ${D}${nonarch_base_libdir}/firmware/pynq-z1-axi-led.bin
}

do_deploy() {
    install -Dm 0644 ${B}/hardware.bit ${DEPLOYDIR}/pynq-z1-axi-led/fpga.bit
    install -Dm 0644 ${B}/hardware.pnr ${DEPLOYDIR}/pynq-z1-axi-led/hardware.pnr
}
addtask deploy after do_compile before do_build

FILES:${PN} = "${nonarch_base_libdir}/firmware/pynq-z1-axi-led.bin"
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-bsp/images/files/image-signed.its" <<'PYNQ_MAINLINE_EOF'
/dts-v1/;

/ {
    description = "Signed PYNQ-Z1 mainline kernel FIT";
    #address-cells = <1>;

    images {
        kernel-0 {
            description = "Linux zImage";
            data = /incbin/("zImage");
            type = "kernel";
            arch = "arm";
            os = "linux";
            compression = "none";
            load = <0x00080000>;
            entry = <0x00080000>;
            hash-0 { algo = "sha256"; };
        };
        fdt-0 {
            description = "PYNQ-Z1 Slot A PS device tree";
            data = /incbin/("system-slota.dtb");
            type = "flat_dt";
            arch = "arm";
            compression = "none";
            hash-0 { algo = "sha256"; };
        };
        fdt-b-0 {
            description = "PYNQ-Z1 Slot B PS device tree";
            data = /incbin/("system-slotb.dtb");
            type = "flat_dt";
            arch = "arm";
            compression = "none";
            hash-0 { algo = "sha256"; };
        };
        fdt-axi-0 {
            description = "OpenXC7 M_AXI_GP0 peripheral DT overlay";
            data = /incbin/("pl-axi-ext.dtbo");
            type = "flat_dt";
            arch = "arm";
            compression = "none";
            hash-0 { algo = "sha256"; };
        };
    };
    configurations {
        default = "conf-1";
        conf-1 {
            description = "Signed Slot A PS-only boot configuration";
            kernel = "kernel-0";
            fdt = "fdt-0";
            signature-0 {
                algo = "sha256,rsa2048";
                key-name-hint = "pynq-fit";
                sign-images = "fdt", "kernel";
            };
        };
        conf-b {
            description = "Signed Slot B PS-only boot configuration";
            kernel = "kernel-0";
            fdt = "fdt-b-0";
            signature-0 {
                algo = "sha256,rsa2048";
                key-name-hint = "pynq-fit";
                sign-images = "fdt", "kernel";
            };
        };
        conf-axi {
            description = "Signed Slot A + OpenXC7 M_AXI_GP0 boot configuration";
            kernel = "kernel-0";
            fdt = "fdt-0", "fdt-axi-0";
            signature-0 {
                algo = "sha256,rsa2048";
                key-name-hint = "pynq-fit";
                sign-images = "fdt", "kernel";
            };
        };
    };
};
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-bsp/images/files/image.its" <<'PYNQ_MAINLINE_EOF'
/dts-v1/;

/ {
    description = "Experimental PYNQ-Z1 mainline kernel";
    #address-cells = <1>;

    images {
        kernel-0 {
            description = "Linux zImage";
            data = /incbin/("zImage");
            type = "kernel";
            arch = "arm";
            os = "linux";
            compression = "none";
            load = <0x00080000>;
            entry = <0x00080000>;
            hash-0 { algo = "sha256"; };
        };
        fdt-0 {
            description = "Experimental PYNQ-Z1 source device tree";
            data = /incbin/("system.dtb");
            type = "flat_dt";
            arch = "arm";
            compression = "none";
            hash-0 { algo = "sha256"; };
        };
        fdt-axi-0 {
            description = "OpenXC7 M_AXI_GP0 peripheral DT overlay";
            data = /incbin/("pl-axi-ext.dtbo");
            type = "flat_dt";
            arch = "arm";
            compression = "none";
            hash-0 { algo = "sha256"; };
        };
    };
    configurations {
        default = "conf-1";
        conf-1 {
            description = "PS-only boot configuration";
            kernel = "kernel-0";
            fdt = "fdt-0";
        };
        conf-axi {
            description = "PS + OpenXC7 M_AXI_GP0 boot configuration";
            kernel = "kernel-0";
            fdt = "fdt-0", "fdt-axi-0";
        };
    };
};
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-bsp/images/pynq-z1-fit-lab_1.0.bb" <<'PYNQ_MAINLINE_EOF'
SUMMARY = "Experimental FIT image for PYNQ-Z1"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"
COMPATIBLE_MACHINE = "^pynq-z1$"
PACKAGE_ARCH = "${MACHINE_ARCH}"

SRC_URI = "file://image.its"
S = "${WORKDIR}"
B = "${WORKDIR}/build"

DEPENDS = "u-boot-mkimage-native dtc-native"
inherit deploy

do_compile[depends] += "virtual/kernel:do_deploy pynq-z1-linux-dtb:do_deploy"
do_compile() {
    install -m 0644 ${DEPLOY_DIR_IMAGE}/zImage ${B}/zImage
    install -m 0644 ${DEPLOY_DIR_IMAGE}/devicetree/zynq-pynq-z1-ps-draft.dtb ${B}/system.dtb
    install -m 0644 ${DEPLOY_DIR_IMAGE}/devicetree/zynq-pynq-z1-axi-led-ext.dtbo ${B}/pl-axi-ext.dtbo
    install -m 0644 ${DEPLOY_DIR_IMAGE}/devicetree/zynq-pynq-z1-axi-led.dtbo ${B}/pl-axi-runtime.dtbo
    install -m 0644 ${WORKDIR}/image.its ${B}/image.its
    cd ${B}
    fdtoverlay -i system.dtb -o verify-axi-ext.dtb pl-axi-ext.dtbo
    fdtoverlay -i system.dtb -o verify-axi-runtime.dtb pl-axi-runtime.dtbo
    mkimage -f image.its image.ub
}

do_deploy() {
    install -Dm 0644 ${B}/image.ub ${DEPLOYDIR}/pynq-z1-fit-lab/image.ub
}
addtask deploy after do_compile before do_build
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-bsp/images/pynq-z1-fit-signed_1.0.bb" <<'PYNQ_MAINLINE_EOF'
SUMMARY = "RSA-2048 signed FIT image for PYNQ-Z1 Verified Boot release profile"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"
COMPATIBLE_MACHINE = "^pynq-z1$"
PACKAGE_ARCH = "${MACHINE_ARCH}"

SRC_URI = "file://image-signed.its"
S = "${WORKDIR}"
B = "${WORKDIR}/build"

DEPENDS = "u-boot-mkimage-native dtc-native openssl-native pynq-fit-keys-native"
inherit deploy

do_compile[depends] += "virtual/kernel:do_deploy pynq-z1-linux-dtb:do_deploy"
do_compile() {
    install -m 0644 ${DEPLOY_DIR_IMAGE}/zImage ${B}/zImage
    install -m 0644 ${DEPLOY_DIR_IMAGE}/devicetree/zynq-pynq-z1-ps-slota.dtb ${B}/system-slota.dtb
    install -m 0644 ${DEPLOY_DIR_IMAGE}/devicetree/zynq-pynq-z1-ps-slotb.dtb ${B}/system-slotb.dtb
    install -m 0644 ${DEPLOY_DIR_IMAGE}/devicetree/zynq-pynq-z1-axi-led-ext.dtbo ${B}/pl-axi-ext.dtbo
    install -m 0644 ${WORKDIR}/image-signed.its ${B}/image-signed.its
    cd ${B}
    fdtoverlay -i system-slota.dtb -o verify-axi-ext.dtb pl-axi-ext.dtbo
    mkimage -f image-signed.its -k "${STAGING_DATADIR_NATIVE}/pynq-fit-keys" -r image.ub
    fdtget -t bx image.ub /configurations/conf-1/signature-0 value | grep -q '[0-9a-f]' || \
        bbfatal "conf-1 RSA-2048 signature value missing in signed image.ub"
    fdtget -t bx image.ub /configurations/conf-b/signature-0 value | grep -q '[0-9a-f]' || \
        bbfatal "conf-b RSA-2048 signature value missing in signed image.ub"
    fdtget -t bx image.ub /configurations/conf-axi/signature-0 value | grep -q '[0-9a-f]' || \
        bbfatal "conf-axi RSA-2048 signature value missing in signed image.ub"
}

do_deploy() {
    install -Dm 0644 ${B}/image.ub ${DEPLOYDIR}/pynq-z1-fit-signed/image.ub
}
addtask deploy after do_compile before do_build
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-bsp/keys/pynq-fit-keys-native_1.0.bb" <<'PYNQ_MAINLINE_EOF'
SUMMARY = "Build-local RSA-2048 signing keypair and public-key DTSI for PYNQ-Z1 Verified Boot"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"

inherit native

DEPENDS = "openssl-native u-boot-mkimage-native dtc-native"
S = "${WORKDIR}"
B = "${WORKDIR}/build"

PYNQ_FIT_KEY_DIR ?= ""
do_compile[file-checksums] += "${@'${PYNQ_FIT_KEY_DIR}/pynq-fit.key:True ${PYNQ_FIT_KEY_DIR}/pynq-fit.crt:True' if d.getVar('PYNQ_FIT_KEY_DIR') else ''}"

do_compile[dirs] = "${B}"
do_compile() {
    if [ -n "${PYNQ_FIT_KEY_DIR}" ]; then
        test -r "${PYNQ_FIT_KEY_DIR}/pynq-fit.key" || \
            bbfatal "Missing ${PYNQ_FIT_KEY_DIR}/pynq-fit.key"
        test -r "${PYNQ_FIT_KEY_DIR}/pynq-fit.crt" || \
            bbfatal "Missing ${PYNQ_FIT_KEY_DIR}/pynq-fit.crt"
        install -m 0600 "${PYNQ_FIT_KEY_DIR}/pynq-fit.key" "${B}/pynq-fit.key"
        install -m 0644 "${PYNQ_FIT_KEY_DIR}/pynq-fit.crt" "${B}/pynq-fit.crt"
    else
        openssl genpkey -algorithm RSA \
            -pkeyopt rsa_keygen_bits:2048 \
            -pkeyopt rsa_keygen_pubexp:65537 \
            -out "${B}/pynq-fit.key"
        chmod 0600 "${B}/pynq-fit.key"
        openssl req -batch -new -x509 \
            -key "${B}/pynq-fit.key" \
            -out "${B}/pynq-fit.crt" \
            -days 3650 \
            -subj "/CN=PYNQ-Z1 Local Build FIT Key/"
    fi

    printf '/dts-v1/;\n/ {\n};\n' | dtc -I dts -O dtb -o "${B}/pubkey.dtb"
    printf 'dummy' > "${B}/dummy.bin"
    printf '/dts-v1/;\n/ { model = "dummy"; };\n' | dtc -I dts -O dtb -o "${B}/dummy.dtb"
    cat > "${B}/probe.its" <<'ITS_EOF'
/dts-v1/;
/ {
    description = "Key extraction probe";
    #address-cells = <1>;
    images {
        kernel-0 {
            data = /incbin/("dummy.bin");
            type = "kernel";
            arch = "arm";
            os = "linux";
            compression = "none";
            load = <0x00080000>;
            entry = <0x00080000>;
            hash-0 { algo = "sha256"; };
        };
        fdt-0 {
            data = /incbin/("dummy.dtb");
            type = "flat_dt";
            arch = "arm";
            compression = "none";
            hash-0 { algo = "sha256"; };
        };
    };
    configurations {
        default = "conf-1";
        conf-1 {
            kernel = "kernel-0";
            fdt = "fdt-0";
            signature-0 {
                algo = "sha256,rsa2048";
                key-name-hint = "pynq-fit";
                sign-images = "fdt", "kernel";
            };
        };
    };
};
ITS_EOF
    (cd "${B}" && mkimage -f probe.its -K pubkey.dtb -k "${B}" -r probe.itb >/dev/null)
    test "$(fdtget "${B}/pubkey.dtb" /signature/key-pynq-fit required)" = "conf" || \
        bbfatal "Generated pubkey.dtb missing required = conf"
    dtc -I dtb -O dts "${B}/pubkey.dtb" | sed '/^\/dts-v1\/;/d' > "${B}/pubkey.dtsi"
}

do_install() {
    install -d -m 0700 "${D}${datadir}/pynq-fit-keys"
    install -m 0600 "${B}/pynq-fit.key" "${D}${datadir}/pynq-fit-keys/pynq-fit.key"
    install -m 0644 "${B}/pynq-fit.crt" "${D}${datadir}/pynq-fit-keys/pynq-fit.crt"
    install -m 0644 "${B}/pubkey.dtsi" "${D}${datadir}/pynq-fit-keys/pubkey.dtsi"
}
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-bsp/u-boot/files/gen_ps7_init_pynq_z1.py" <<'PYNQ_MAINLINE_EOF'
#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""
Open-source Zynq-7000 PS7 + 16-bit DDR3-1066 initializer generator for PYNQ-Z1.

Synthesizes U-Boot SPL's `ps7_init_gpl.c` directly from:
  - AMD/Xilinx UG585 Zynq-7000 SoC Technical Reference Manual (Ch. 2, 10, 25,
    and Appendix B SLCR / DDRC / DDRIOB / UART / GPIO register definitions);
  - JEDEC JESD79-3F DDR3-1066F timing parameters for Micron MT41K256M16 /
    MT41J256M16 RE-125 (256 Meg x 16 = 512 MiB, 15 row / 10 col / 3 bank bits);
  - Digilent PYNQ-Z1 schematic MIO pinout, 50 MHz PS_CLK crystal, and PCB +
    XC7Z020-CLG400 package flight-time delays.

No Vivado, HSI, or XSCT installation or pre-generated C tables are used.
"""

from __future__ import annotations

import argparse
import math
import sys

# AMD UG585 Table 25-6: PLL loop filter (PLL_CP, PLL_RES, LOCK_CNT) by FBDIV
UG585_PLL_TABLE = {
    20: (2, 12, 500),  # 0x001F42C0 (IO PLL:  50 MHz * 20 = 1000 MHz)
    21: (2, 12, 475),  # 0x001DB2C0 (DDR PLL: 50 MHz * 21 = 1050 MHz)
    26: (2, 12, 375),  # 0x001772C0 (ARM PLL: 50 MHz * 26 = 1300 MHz)
}

PYNQ_Z1_SPEC = {
    "ps_clk_mhz": 50.0,
    "arm_pll_fbdiv": 26,   # 1300 MHz -> CPU 650 MHz (divisor 2, 6:2:1)
    "ddr_pll_fbdiv": 21,   # 1050 MHz -> DDR 3x=525 MHz (div 2), 2x=350 MHz (div 3)
    "io_pll_fbdiv": 20,    # 1000 MHz
    "cpu_div": 2,
    "ddr_3x_div": 2,
    "ddr_2x_div": 3,
    "dci_div0": 52,        # 1050 / (52 * 2) = 10.096 MHz
    "dci_div1": 2,
    "gem0_div0": 8,        # 1000 / (8 * 1) = 125 MHz RGMII
    "gem0_div1": 1,
    "lqspi_div": 5,        # 1000 / 5 = 200 MHz
    "sdio_div": 20,        # 1000 / 20 = 50 MHz
    "uart_div": 10,        # 1000 / 10 = 100 MHz
    "pcap_div": 5,         # 1000 / 5 = 200 MHz
    # PYNQ-Z1 PL fabric clocks FCLK0..3: 100, 142.86, 200, 166.67 MHz
    "fclk_divs": [(5, 2), (7, 1), (5, 1), (3, 2)],
    "uart0_baud": 115200,
    "uart0_bdiv": 6,       # 100 MHz / (124 * (6 + 1)) = 115207.37 Bd (+0.006%)
    # DDR3-1066F (MT41J256M16 RE-125 / MT41K256M16, 4 Gb = 256M x 16)
    "ddr": {
        "bus_width_bits": 16,
        "row_bits": 15,
        "col_bits": 10,
        "bank_bits": 3,
        "cl": 7,
        "cwl": 6,
        "bl": 8,
        "t_rcd_ck": 7,
        "t_rp_ck": 7,
        "t_rc_ns": 48.91,
        "t_ras_min_ns": 35.0,
        "t_faw_ns": 40.0,
        "t_rfc_ns": 300.0,
        "t_rrd_ns": 10.0,
        "t_wr_ns": 15.0,
        "t_refi_ns": 7800.0,
        "t_zqcs_interval_ns": 100_000_000.0,
        "t_rst_ns": 200_000.0,
        "t_cke_pre_ns": 700_000.0,
        # Digilent PYNQ-Z1 PCB trace lengths (mm) & XC7Z020-CLG400 package delays (ps)
        "ps_per_mm": 160.0 / 25.4,
        "clk_pcb_mm": [25.8, 25.8, 0.0, 0.0],
        "clk_pkg_ps": [80.4535, 80.4535, 80.4535, 80.4535],
        "dqs_pcb_mm": [15.6, 18.8, 0.0, 0.0],
        "dqs_pkg_ps": [105.056, 66.904, 89.1715, 113.63],
        "dq_pcb_mm": [16.5, 18.0, 0.0, 0.0],
        "dq_pkg_ps": [98.503, 68.5855, 90.295, 103.977],
    },
}


def mw(addr: int, mask: int, val: int) -> str:
    return f"EMIT_MASKWRITE(0x{addr:08X}, 0x{mask:08X}U, 0x{val:08X}U)"


def wr(addr: int, val: int) -> str:
    return f"EMIT_WRITE(0x{addr:08X}, 0x{val:08X}U)"


def mp(addr: int, mask: int) -> str:
    return f"EMIT_MASKPOLL(0x{addr:08X}, 0x{mask:08X}U)"


def md(addr: int, delay_ms: int) -> str:
    return f"EMIT_MASKDELAY(0x{addr:08X}, 0x{delay_ms:08X}U)"


def mio_reg_val(io_1v8: bool, pullup: bool, fast: bool, hstl_rcvr: bool,
                l3: int, l2: int, l1: int, l0: int, tri: bool) -> int:
    # UG585 SLCR.MIO_PIN_xx:
    # [13] DISABLE_RCVR, [12] PULLUP, [11:9] IO_TYPE (LVCMOS33=0b011, LVCMOS18=0b001,
    # HSTL=0b100), [8] SPEED, [7:5] L3_SEL, [4:3] L2_SEL, [2] L1_SEL, [1] L0_SEL, [0] TRI
    if hstl_rcvr:
        io_type = 0b001     # LVCMOS18 / HSTL class on Bank 1 RGMII RX
        disable_rcvr = 0    # differential/HSTL input receiver active -> bit13=0
    else:
        io_type = 0b001 if io_1v8 else 0b011
        disable_rcvr = 0
    # Note: on Zynq-7000 LVCMOS33=0b011 (0x600), LVCMOS18=0b001 (0x200)
    return (
        (disable_rcvr << 13)
        | ((1 if pullup else 0) << 12)
        | (io_type << 9)
        | ((1 if fast else 0) << 8)
        | ((l3 & 0x7) << 5)
        | ((l2 & 0x3) << 3)
        | ((l1 & 0x1) << 2)
        | ((l0 & 0x1) << 1)
        | (1 if tri else 0)
    )


def build_mio_table(si_ver: int) -> list[str]:
    ops = [wr(0xF8000008, 0x0000DF0D)]
    # DDRIOB_ADDR0/1 (0xB40, 0xB44), DATA0/1 (0xB48, 0xB4C), DIFF0/1 (0xB50, 0xB54), CLOCK (0xB58)
    # 16-bit DDR3 uses byte lanes 0..1 (DATA0=0x0672, DIFF0=0x0674) and disables lanes 2..3 (0x0800)
    ops += [
        mw(0xF8000B40, 0x00000FFF, 0x00000600),
        mw(0xF8000B44, 0x00000FFF, 0x00000600),
        mw(0xF8000B48, 0x00000FFF, 0x00000672),
        mw(0xF8000B4C, 0x00000FFF, 0x00000800),
        mw(0xF8000B50, 0x00000FFF, 0x00000674),
        mw(0xF8000B54, 0x00000FFF, 0x00000800),
        mw(0xF8000B58, 0x00000FFF, 0x00000600),
        wr(0xF8000B5C, 0x0018C61C),
        wr(0xF8000B60, 0x00F9861C),
        wr(0xF8000B64, 0x00F9861C),
        wr(0xF8000B68, 0x00F9861C),
        mw(0xF8000B6C, 0x000073FF if si_ver == 1 else 0x00007FFF, 0x00000220),
        mw(0xF8000B70, 0x00000001 if si_ver == 3 else 0x00000021,
           0x00000001 if si_ver == 3 else 0x00000021),
        mw(0xF8000B70, 0x00000021, 0x00000020),
        mw(0xF8000B70, 0x07FEFFFF if si_ver == 3 else 0x07FFFFFF, 0x00000823),
    ]

    # PYNQ-Z1 MIO 0..53 pin muxing per schematic & UG585 SLCR.MIO_PIN_00..53:
    # Bank 0 (MIO 0..15) = LVCMOS 3.3V; Bank 1 (MIO 16..53) = LVCMOS 1.8V
    for pin in range(54):
        b1 = pin >= 16
        mask = 0x00003FFF
        if pin == 0:                         # GPIO[0]
            val = mio_reg_val(b1, True, False, False, 0, 0, 0, 0, False)
        elif pin == 1:                       # QSPI0_SS_B (L0=1, pullup=1)
            val = mio_reg_val(b1, True, False, False, 0, 0, 0, 1, False)
        elif 2 <= pin <= 6 or pin == 8:      # QSPI0_IO[0..3], SCLK, FBCLK (pullup=0)
            val = mio_reg_val(b1, False, False, False, 0, 0, 0, 1, False)
        elif pin in (7, 9, 10, 11, 12, 13):  # GPIO[7], ENET_RST(9), GPIO[10..13]
            val = mio_reg_val(b1, pin != 7, False, False, 0, 0, 0, 0, False)
        elif pin == 14:                      # UART0_RX (L3=7, TRI=1)
            val = mio_reg_val(b1, True, False, False, 7, 0, 0, 0, True)
        elif pin == 15:                      # UART0_TX (L3=7, TRI=0)
            val = mio_reg_val(b1, True, False, False, 7, 0, 0, 0, False)
        elif 16 <= pin <= 21:                # GEM0 RGMII TX_CLK, TXD[0..3], TX_CTL (L0=1)
            val = mio_reg_val(b1, True, False, False, 0, 0, 0, 1, False)
        elif 22 <= pin <= 27:                # GEM0 RGMII RX_CLK, RXD[0..3], RX_CTL (L0=1, TRI=1)
            val = mio_reg_val(b1, True, False, False, 0, 0, 0, 1, True)
        elif 28 <= pin <= 39:                # USB0 ULPI (L1=1; DIR=29, NXT=31, CLK=36 are inputs TRI=1)
            tri = pin in (29, 31, 36)
            val = mio_reg_val(b1, True, False, False, 0, 0, 1, 0, tri)
        elif 40 <= pin <= 45:                # SD0 CLK, CMD, DATA[0..3] (L3=4)
            val = mio_reg_val(b1, True, False, False, 4, 0, 0, 0, False)
        elif pin == 46:                      # GPIO[46] USB0_RST
            val = mio_reg_val(b1, True, False, False, 0, 0, 0, 0, False)
        elif pin == 47:                      # GPIO/SD0_CD input (TRI=1; mask preserves [7:1])
            mask = 0x00003F01
            val = mio_reg_val(b1, True, False, False, 0, 0, 0, 0, True)
        elif 48 <= pin <= 51:                # GPIO[48..51]
            val = mio_reg_val(b1, True, False, False, 0, 0, 0, 0, False)
        elif pin == 52:                      # GEM0 MDC (L3=4, TRI=0)
            val = mio_reg_val(b1, True, False, False, 4, 0, 0, 0, False)
        else:                                # pin 53: GEM0 MDIO (L3=4, TRI=0)
            val = mio_reg_val(b1, True, False, False, 4, 0, 0, 0, False)
        ops.append(mw(0xF8000700 + 4 * pin, mask, val))

    # SLCR.SD0_WP_CD_SEL (0xF8000830): SDIO0_CD = MIO 47 (0x2F << 16), WP = dummy 55 (0x37)
    ops.append(mw(0xF8000830, 0x003F003F, (47 << 16) | 55))
    ops.append(wr(0xF8000004, 0x0000767B))
    ops.append("EMIT_EXIT()")
    return ops


def emit_single_pll(cfg_addr: int, ctrl_addr: int, lock_bit: int, fbdiv: int) -> list[str]:
    cp, res, lock_cnt = UG585_PLL_TABLE[fbdiv]
    cfg_val = (lock_cnt << 12) | (cp << 8) | (res << 4)
    return [
        mw(cfg_addr, 0x003FFFF0, cfg_val),
        mw(ctrl_addr, 0x0007F000, fbdiv << 12),
        mw(ctrl_addr, 0x00000010, 0x00000010),  # PLL_BYPASS_FORCE = 1
        mw(ctrl_addr, 0x00000001, 0x00000001),  # PLL_RESET = 1
        mw(ctrl_addr, 0x00000001, 0x00000000),  # PLL_RESET = 0
        mp(0xF800010C, lock_bit),               # wait for PLL_STATUS lock
        mw(ctrl_addr, 0x00000010, 0x00000000),  # PLL_BYPASS_FORCE = 0
    ]


def build_pll_table(spec: dict) -> list[str]:
    ops = [wr(0xF8000008, 0x0000DF0D)]
    ops += emit_single_pll(0xF8000110, 0xF8000100, 0x1, spec["arm_pll_fbdiv"])
    # ARM_CLK_CTRL: all CPU clocks active (0x1F << 24), SRCSEL=ARM_PLL(0), DIVISOR=2
    ops.append(mw(0xF8000120, 0x1F003F30, (0x1F << 24) | (spec["cpu_div"] << 8)))
    ops += emit_single_pll(0xF8000114, 0xF8000104, 0x2, spec["ddr_pll_fbdiv"])
    # DDR_CLK_CTRL: 2XCLK_DIV(31:26)=3, 3XCLK_DIV(25:20)=2, 2XCLKACT(1)=1, 3XCLKACT(0)=1
    ddr_clk_val = (spec["ddr_2x_div"] << 26) | (spec["ddr_3x_div"] << 20) | 0x3
    ops.append(mw(0xF8000124, 0xFFF00003, ddr_clk_val))
    ops += emit_single_pll(0xF8000118, 0xF8000108, 0x4, spec["io_pll_fbdiv"])
    ops.append(wr(0xF8000004, 0x0000767B))
    ops.append("EMIT_EXIT()")
    return ops


def build_clock_table(spec: dict) -> list[str]:
    ops = [
        wr(0xF8000008, 0x0000DF0D),
        mw(0xF8000128, 0x03F03F01, (spec["dci_div1"] << 20) | (spec["dci_div0"] << 8) | 1),
        mw(0xF8000138, 0x00000011, 0x00000001),  # GEM0_RCLK_CTRL
        mw(0xF8000140, 0x03F03F71, (spec["gem0_div1"] << 20) | (spec["gem0_div0"] << 8) | 1),
        mw(0xF800014C, 0x00003F31, (spec["lqspi_div"] << 8) | 1),
        mw(0xF8000150, 0x00003F33, (spec["sdio_div"] << 8) | 1),
        mw(0xF8000154, 0x00003F33, (spec["uart_div"] << 8) | 1),
        mw(0xF8000168, 0x00003F31, (spec["pcap_div"] << 8) | 1),
    ]
    for idx, (div0, div1) in enumerate(spec["fclk_divs"]):
        ops.append(mw(0xF8000170 + 0x10 * idx, 0x03F03F30, (div1 << 20) | (div0 << 8)))
    # CLK_621_TRUE = 1; APER_CLK_CTRL enables DMA, USB0, USB1(clk), GEM0, SDIO0, UART0, GPIO, LQSPI, SMC
    aper_val = (
        (1 << 0) | (1 << 2) | (1 << 3) | (1 << 6) | (1 << 10)
        | (1 << 18) | (1 << 19) | (1 << 20) | (1 << 22) | (1 << 23) | (1 << 24)
    )
    ops += [
        mw(0xF80001C4, 0x00000001, 0x00000001),
        mw(0xF800012C, 0x01FFCCCD, aper_val),
        wr(0xF8000004, 0x0000767B),
        "EMIT_EXIT()",
    ]
    return ops


def build_ddr_table(spec: dict, si_ver: int) -> list[str]:
    d = spec["ddr"]
    ddr_mhz = spec["ps_clk_mhz"] * spec["ddr_pll_fbdiv"] / spec["ddr_3x_div"]
    tck = 1000.0 / ddr_mhz  # 1.9047619 ns at 525 MHz

    # JEDEC cycle counts derived from ns & tCK
    t_rfc_nom_x32 = int(d["t_refi_ns"] / (32.0 * tck))           # 0x7F
    t_rc = math.ceil(d["t_rc_ns"] / tck)                         # 0x1A
    t_rfc_min = math.ceil(d["t_rfc_ns"] / tck)                   # 0x9E
    t_wr = math.ceil(d["t_wr_ns"] / tck)                         # 8
    wr2pre = d["cwl"] + (d["bl"] // 2) + t_wr                    # 18 (0x12)
    t_faw = math.ceil(d["t_faw_ns"] / tck)                       # 21 (0x15)
    t_ras_min = math.ceil(d["t_ras_min_ns"] / tck)               # 19 (0x13)
    t_ras_max = int((9.0 * d["t_refi_ns"]) / (1024.0 * tck))     # 35 (0x23)
    t_rrd = max(4, math.ceil(d["t_rrd_ns"] / tck))               # 6
    wl = d["cwl"] - 1                                            # 5
    rl = d["cl"]                                                 # 7
    rd2wr = rl + (d["bl"] // 2) + 2 - wl - 1                     # 7
    wr2rd = d["cwl"] + (d["bl"] // 2) + max(4, math.ceil(7.5 / tck))  # 14 (0xE)
    pre_cke_x1024 = math.ceil(d["t_cke_pre_ns"] / (1024.0 * tck))     # 0x167
    zq_short_x1024 = int(d["t_zqcs_interval_ns"] / (1024.0 * tck))    # 0xC845
    dram_rstn_x1024 = math.ceil(d["t_rst_ns"] / (1024.0 * tck))       # 0x67

    # Mode registers: MR0 (CL=7 -> 3<<4, DLL_RST=1<<8, WR=8 -> 4<<9 => 0x0930), EMR1=0x0004, EMR2=0x0008
    mr0 = ((t_wr - 4) << 9) | (1 << 8) | ((d["cl"] - 4) << 4)
    emr1 = 0x0004
    emr2 = (d["cwl"] - 5) << 3

    # 16-bit bus width: data_bus_width = 1 ([3:2]=0x4), rdwr_idle_gap = 1 ([13:7]=0x80)
    bus_width_code = 1 if d["bus_width_bits"] == 16 else 0
    ddrc_ctrl_locked = (1 << 7) | (bus_width_code << 2)

    # Row address map: 15 row bits (row_b0..b14 = 5, unused row_b15 = 0xF -> 0x0F555555)
    row_map = 0
    for nib in range(7):
        max_row_idx = [0, 1, 11, 12, 13, 14, 15][nib]
        row_map |= (0x5 if max_row_idx < d["row_bits"] else 0xF) << (4 * nib)

    # PCB + CLG400 package propagation delays -> UG585 Ch. 10.6.4 PHY slave ratio seeds
    wrlvl_gatelvl = []
    wr_dqs_ratios = []
    fifo_we_ratios = []
    wr_data_ratios = []
    for lane in range(4):
        t_clk_ps = d["clk_pkg_ps"][lane] + d["clk_pcb_mm"][lane] * d["ps_per_mm"]
        t_dqs_ps = d["dqs_pkg_ps"][lane] + d["dqs_pcb_mm"][lane] * d["ps_per_mm"]
        t_dq_ps = d["dq_pkg_ps"][lane] + d["dq_pcb_mm"][lane] * d["ps_per_mm"]
        bd_ns = round((t_clk_ps + t_dq_ps) / 2000.0, 3)
        d2c_ns = round((t_clk_ps - t_dqs_ps) / 1000.0, 3)

        # Write DQS slave ratio (half-cycle 0x80 + truncated DQS-to-CLK offset in 1/256 tCK)
        wr_dqs = 0x80 + int(d2c_ns * 256.0 / tck) # 0x85, 0x87, 0x7F, 0x7C
        wr_data = wr_dqs + 0x40                   # +90 deg DQ shift: 0xC5, 0xC7, 0xBF, 0xBC
        wrlvl = max(0, wr_dqs - 0x80)             # 0x05, 0x07, 0x00, 0x00
        rt_units = round(2.0 * bd_ns * 256.0 / tck)
        gatelvl = 95 + rt_units                   # 0x9B, 0x98, 0x76, 0x78
        fifo_we = 180 + rt_units                  # 0xF0, 0xED, 0xCB, 0xCD

        wrlvl_gatelvl.append((gatelvl << 10) | wrlvl)
        wr_dqs_ratios.append(wr_dqs)
        fifo_we_ratios.append(fifo_we)
        wr_data_ratios.append(wr_data)

    ops = [
        mw(0xF8006000, 0x0001FFFF, ddrc_ctrl_locked),
        mw(0xF8006004, 0x0007FFFF if si_ver == 3 else 0x1FFFFFFF,
           (0x00001000 if si_ver == 3 else 0x00081000) | t_rfc_nom_x32),
        mw(0xF8006008, 0x03FFFFFF, 0x03C0780F),
        mw(0xF800600C, 0x03FFFFFF, 0x02001001),
        mw(0xF8006010, 0x03FFFFFF, 0x00014001),
        mw(0xF8006014, 0x001FFFFF, (0x10 << 14) | (t_rfc_min << 6) | t_rc),
        mw(0xF8006018, 0xF7FFFFFF,
           (4 << 28) | (t_ras_min << 22) | (t_ras_max << 16) | (t_faw << 10) | (6 << 5) | wr2pre),
        wr(0xF800601C, (d["t_rcd_ck"] << 28) | (4 << 23) | (4 << 15) | (wr2rd << 10) | (rd2wr << 5) | wl),
        mw(0xF8006020, 0x7FDFFFFC if si_ver == 3 else 0xFFFFFFFC,
           (1 << 29) | (rl << 24) | ((0 if si_ver == 3 else 1) << 21) | (8 << 16)
           | (d["t_rp_ck"] << 12) | (2 << 8) | (t_rrd << 5) | (4 << 2)),
        mw(0xF8006024, 0x0FFFFFC3 if si_ver == 3 else 0x0FFFFFFF,
           0x00000000 if si_ver == 3 else 0x0000003C),
        mw(0xF8006028, 0x00003FFF, 0x00002007),
        wr(0xF800602C, emr2),
        wr(0xF8006030, (emr1 << 16) | mr0),
        mw(0xF8006034, 0x13FF3FFF, (1 << 16) | (pre_cke_x1024 << 4) | 4),
        mw(0xF8006038, 0x00000003 if si_ver == 3 else 0x00001FC3, 0x00000000),
        mw(0xF800603C, 0x000FFFFF, 0x00000666),
        wr(0xF8006040, 0xFFFF0000),
        mw(0xF8006044, 0x0FFFFFFF, row_map),
        mw(0xF8006048, 0x0003F03F if si_ver == 3 else 0x3FFFFFFF,
           0x0003C008 if si_ver == 3 else 0x0003C248),
        mw(0xF8006050, 0xFF0F8FFF, 0x77010800),
        mw(0xF8006058, 0x00010000 if si_ver == 3 else 0x0001FFFF,
           0x00000000 if si_ver == 3 else 0x00000101),
        mw(0xF800605C, 0x0000FFFF, 0x00005003),
        mw(0xF8006060, 0x000017FF, 0x0000003E),
        mw(0xF8006064, 0x00021FE0, 0x00020000),
        mw(0xF8006068, 0x03FFFFFF, 0x00284141),
        mw(0xF800606C, 0x0000FFFF, 0x00001610),
    ]
    if si_ver >= 2:
        ops += [
            mw(0xF8006078, 0x03FFFFFF, 0x00466111),
            mw(0xF800607C, 0x000FFFFF, 0x00032222),
        ]
    if si_ver < 3:
        ops.append(mw(0xF80060A0, 0x00FFFFFF, 0x00008000))
    ops += [
        wr(0xF80060A4, 0x10200802),
        mw(0xF80060A8, 0x0FFFFFFF, (dram_rstn_x1024 << 20) | zq_short_x1024),
        mw(0xF80060AC, 0x000001FF, 0x000001FE),
        mw(0xF80060B0, 0x1FFFFFFF, 0x1CFFFFFF),
        mw(0xF80060B4, 0x00000200 if si_ver == 3 else 0x000007FF, 0x00000200),
        mw(0xF80060B8, 0x01FFFFFF, 0x00200066),
        mw(0xF80060C4, 0x00000003, 0x00000000),
        mw(0xF80060C8, 0x000000FF, 0x00000000),
        mw(0xF80060DC, 0x00000001, 0x00000000),
        mw(0xF80060F0, 0x0000FFFF, 0x00000000),
        mw(0xF80060F4, 0x0000000F, 0x00000008),
        mw(0xF8006114, 0x000000FF, 0x00000000),
    ]
    slice_mask = 0x7FFFFFCF if si_ver == 3 else 0x7FFFFFFF
    for lane in range(4):
        in_use = 1 if (lane < (d["bus_width_bits"] // 8)) else 0
        ops.append(mw(0xF8006118 + 4 * lane, slice_mask, 0x40000000 | in_use))
    for lane in range(4):
        ops.append(mw(0xF800612C + 4 * lane, 0x000FFFFF, wrlvl_gatelvl[lane]))
    for lane in range(4):
        ops.append(mw(0xF8006140 + 4 * lane, 0x000FFFFF, 0x00000035))
    for lane in range(4):
        ops.append(mw(0xF8006154 + 4 * lane, 0x000FFFFF, wr_dqs_ratios[lane]))
    for lane in range(4):
        ops.append(mw(0xF8006168 + 4 * lane, 0x001FFFFF, fifo_we_ratios[lane]))
    for lane in range(4):
        ops.append(mw(0xF800617C + 4 * lane, 0x000FFFFF, wr_data_ratios[lane]))
    if si_ver == 3:
        ops.append(mw(0xF8006190, 0x6FFFFEFE, 0x00040080))
    else:
        ops.append(wr(0xF8006190, 0x10040080))
    ops += [
        mw(0xF8006194, 0x000FFFFF, 0x0001FC82),
        wr(0xF8006204, 0x00000000),
    ]
    wr_port_mask = 0x000703FF if si_ver == 3 else 0x000F03FF
    wr_port_val = 0x000003FF if si_ver == 3 else 0x000803FF
    for port in range(4):
        ops.append(mw(0xF8006208 + 4 * port, wr_port_mask, wr_port_val))
    for port in range(4):
        ops.append(mw(0xF8006218 + 4 * port, 0x000F03FF, 0x000003FF))
    ops += [
        mw(0xF80062A8, 0x00000FF5 if si_ver == 3 else 0x00000FF7, 0x00000000),
        wr(0xF80062AC, 0x00000000),
        mw(0xF80062B0, 0x003FFFFF, 0x00005125),
        mw(0xF80062B4, 0x0003FFFF, 0x000012A6),
        mp(0xF8000B74, 0x00002000),                     # poll DDRIOB.DCI_STATUS[13] DONE
        mw(0xF8006000, 0x0001FFFF, ddrc_ctrl_locked | 1),  # release DDRC soft_rstb
        mp(0xF8006054, 0x00000007),                     # poll DDRC.MODE_STS_REG operating
        "EMIT_EXIT()",
    ]
    return ops


def build_peripherals_table(spec: dict, si_ver: int) -> list[str]:
    uart_clk_hz = (spec["ps_clk_mhz"] * spec["io_pll_fbdiv"] * 1_000_000.0) / spec["uart_div"]
    bdiv = spec["uart0_bdiv"]
    cd = int(round(uart_clk_hz / (spec["uart0_baud"] * (bdiv + 1))))  # 124 (0x7C)

    # Active-low 1 ms reset pulses on USB0_RST (MIO 46 -> Bank1 bit 14 = 0x4000)
    # and ENET0_RST (MIO 9 -> Bank0 bit 9 = 0x0200)
    b1_bit = 1 << (46 - 32)
    b1_mask_data_hi = ((~b1_bit & 0xFFFF) << 16) | b1_bit   # 0xBFFF4000
    b1_mask_data_lo = ((~b1_bit & 0xFFFF) << 16) | 0        # 0xBFFF0000
    b0_bit = 1 << 9
    b0_mask_data_hi = ((~b0_bit & 0xFFFF) << 16) | b0_bit   # 0xFDFF0200
    b0_mask_data_lo = ((~b0_bit & 0xFFFF) << 16) | 0        # 0xFDFF0000

    return [
        wr(0xF8000008, 0x0000DF0D),
        mw(0xF8000B48, 0x00000180, 0x00000180),
        mw(0xF8000B4C, 0x00000180, 0x00000000),
        mw(0xF8000B50, 0x00000180, 0x00000180),
        mw(0xF8000B54, 0x00000180, 0x00000000),
        wr(0xF8000004, 0x0000767B),
        mw(0xE0000034, 0x000000FF, bdiv),
        mw(0xE0000018, 0x0000FFFF, cd),
        mw(0xE0000000, 0x000001FF, 0x00000017),
        mw(0xE0000004, 0x000003FF if si_ver == 3 else 0x00000FFF, 0x00000020),
        mw(0xE000D000, 0x00080000, 0x00080000),
        mw(0xF8007000, 0x20000000, 0x00000000),
        mw(0xE000A244, 0x003FFFFF, b1_bit),
        wr(0xE000A008, b1_mask_data_hi),
        mw(0xE000A248, 0x003FFFFF, b1_bit),
        wr(0xE000A008, b1_mask_data_lo),
        md(0xF8F00200, 1),
        wr(0xE000A008, b1_mask_data_hi),
        mw(0xE000A204, 0x003FFFFF, b0_bit),
        wr(0xE000A000, b0_mask_data_hi),
        mw(0xE000A208, 0x003FFFFF, b0_bit),
        wr(0xE000A000, b0_mask_data_lo),
        md(0xF8F00200, 1),
        wr(0xE000A000, b0_mask_data_hi),
        "EMIT_EXIT()",
    ]


def build_post_config_table() -> list[str]:
    return [
        wr(0xF8000008, 0x0000DF0D),
        mw(0xF8000900, 0x0000000F, 0x0000000F),
        wr(0xF8000240, 0x00000000),
        wr(0xF8000004, 0x0000767B),
        "EMIT_EXIT()",
    ]


def generate_c_source(spec: dict) -> str:
    blocks = []
    for si_ver, suffix in [(1, "1_0"), (2, "2_0"), (3, "3_0")]:
        sections = [
            (f"ps7_mio_init_data_{suffix}", build_mio_table(si_ver)),
            (f"ps7_pll_init_data_{suffix}", build_pll_table(spec)),
            (f"ps7_clock_init_data_{suffix}", build_clock_table(spec)),
            (f"ps7_ddr_init_data_{suffix}", build_ddr_table(spec, si_ver)),
            (f"ps7_peripherals_init_data_{suffix}", build_peripherals_table(spec, si_ver)),
            (f"ps7_post_config_{suffix}", build_post_config_table()),
        ]
        for name, ops in sections:
            body = "\n".join(f"\t{op}," for op in ops)
            blocks.append(f"static unsigned long {name}[] = {{\n{body}\n}};")

    tables_c = "\n\n".join(blocks)
    return f"""// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * Digilent PYNQ-Z1 (XC7Z020-1CLG400C) Zynq-7000 PS7 + 16-bit DDR3-1066 SPL init.
 *
 * Generated deterministically by gen_ps7_init_pynq_z1.py from AMD UG585 register
 * equations, Micron MT41K256M16 / MT41J256M16 RE-125 JEDEC timings, and PYNQ-Z1
 * schematic / PCB flight-time parameters without Vivado or HSI.
 */

#include <asm/arch/ps7_init_gpl.h>

{tables_c}

int ps7_post_config(void)
{{
	unsigned long si_ver = ps7GetSiliconVersion();

	if (si_ver == PCW_SILICON_VERSION_1)
		return ps7_config(ps7_post_config_1_0);
	if (si_ver == PCW_SILICON_VERSION_2)
		return ps7_config(ps7_post_config_2_0);
	return ps7_config(ps7_post_config_3_0);
}}

static int ps7_init_version(unsigned long *mio, unsigned long *pll,
			    unsigned long *clock, unsigned long *ddr,
			    unsigned long *peripherals)
{{
	int ret;

	ret = ps7_config(mio);
	if (ret != PS7_INIT_SUCCESS)
		return ret;
	ret = ps7_config(pll);
	if (ret != PS7_INIT_SUCCESS)
		return ret;
	ret = ps7_config(clock);
	if (ret != PS7_INIT_SUCCESS)
		return ret;
	ret = ps7_config(ddr);
	if (ret != PS7_INIT_SUCCESS)
		return ret;
	return ps7_config(peripherals);
}}

int ps7_init(void)
{{
	unsigned long si_ver = ps7GetSiliconVersion();

	if (si_ver == PCW_SILICON_VERSION_1)
		return ps7_init_version(ps7_mio_init_data_1_0,
					ps7_pll_init_data_1_0,
					ps7_clock_init_data_1_0,
					ps7_ddr_init_data_1_0,
					ps7_peripherals_init_data_1_0);
	if (si_ver == PCW_SILICON_VERSION_2)
		return ps7_init_version(ps7_mio_init_data_2_0,
					ps7_pll_init_data_2_0,
					ps7_clock_init_data_2_0,
					ps7_ddr_init_data_2_0,
					ps7_peripherals_init_data_2_0);
	return ps7_init_version(ps7_mio_init_data_3_0,
				ps7_pll_init_data_3_0,
				ps7_clock_init_data_3_0,
				ps7_ddr_init_data_3_0,
				ps7_peripherals_init_data_3_0);
}}
"""


def run_self_test(spec: dict) -> None:
    import re
    for si_ver in (1, 2, 3):
        ddr = build_ddr_table(spec, si_ver)
        assert ddr[0] == "EMIT_MASKWRITE(0xF8006000, 0x0001FFFFU, 0x00000084U)", ddr[0]
        assert ddr[-3] == "EMIT_MASKWRITE(0xF8006000, 0x0001FFFFU, 0x00000085U)", ddr[-3]
        assert ddr[-2] == "EMIT_MASKPOLL(0xF8006054, 0x00000007U)", ddr[-2]
        clk = build_clock_table(spec)
        # Verify PYNQ-Z1 FCLK0..3: 100 MHz, 142.86 MHz, 200 MHz, 166.67 MHz
        assert "EMIT_MASKWRITE(0xF8000170, 0x03F03F30U, 0x00200500U)" in clk
        assert "EMIT_MASKWRITE(0xF8000180, 0x03F03F30U, 0x00100700U)" in clk
        assert "EMIT_MASKWRITE(0xF8000190, 0x03F03F30U, 0x00100500U)" in clk
        assert "EMIT_MASKWRITE(0xF80001A0, 0x03F03F30U, 0x00200300U)" in clk
        for tbl in (build_mio_table(si_ver), build_pll_table(spec), clk, ddr,
                    build_peripherals_table(spec, si_ver), build_post_config_table()):
            assert tbl[-1] == "EMIT_EXIT()"
            slcr_unlocked = False
            for op in tbl[:-1]:
                m = re.match(r"EMIT_\w+\(0x([0-9A-F]{8})", op)
                assert m, op
                addr = int(m.group(1), 16)
                assert (addr & 0x3) == 0 and addr >= 0xE0000000, op
                if addr == 0xF8000008:
                    slcr_unlocked = True
                elif addr == 0xF8000004:
                    assert slcr_unlocked, "SLCR lock without unlock"
                    slcr_unlocked = False
            assert not slcr_unlocked, "Unclosed SLCR unlock"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("-o", "--output", help="Output path for ps7_init_gpl.c")
    parser.add_argument("--self-test", action="store_true", help="Run invariant self-tests")
    args = parser.parse_args()

    run_self_test(PYNQ_Z1_SPEC)
    c_src = generate_c_source(PYNQ_Z1_SPEC)
    if args.output:
        with open(args.output, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(c_src)
    elif not args.self_test:
        sys.stdout.write(c_src)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-bsp/u-boot/files/pynq-z1-spl-release.cfg" <<'PYNQ_MAINLINE_EOF'
CONFIG_LOCALVERSION="-pynq-z1-spl-release"
CONFIG_BOOTDELAY=-2
CONFIG_AUTOBOOT_KEYED=y
# CONFIG_AUTOBOOT_KEYED_CTRLC is not set
# CONFIG_DISTRO_DEFAULTS is not set
# CONFIG_LEGACY_IMAGE_FORMAT is not set
# CONFIG_CMD_BOOTZ is not set
CONFIG_HUSH_PARSER=y
CONFIG_CMD_BOOTM=y
CONFIG_CMD_IMPORTENV=y
CONFIG_CMD_MEMORY=y
CONFIG_CMD_MMC=y
CONFIG_CMD_FAT=y
CONFIG_CMD_ITEST=y
CONFIG_CMD_SETEXPR=y
CONFIG_FIT_SIGNATURE=y
CONFIG_RSA=y
CONFIG_BOOTCOMMAND="setenv bootargs; setenv board_ethaddr; setenv active_slot a; setenv try_slot; if fatload mmc 0:1 0x03100000 uEnv.txt; then if env import -t -r 0x03100000 ${filesize} board_ethaddr active_slot try_slot; then if test x${board_ethaddr} != x; then env set -f ethaddr ${board_ethaddr}; fi; fi; fi; mw.l 0xf8000008 0xdf0d; mw.l 0xf8000240 0xf; mw.l 0xf8000900 0x0; mw.l 0xf8000900 0xa; setexpr rstate *0xf8000258 '&' 0xf0000000; setexpr rlow *0xf8000258 '&' 0x0fffffff; if test x${try_slot} = xa -o x${try_slot} = xb; then if itest 0x${rstate} != 0xa0000000; then setexpr rnew 0x${rlow} '|' 0xa0000000; mw.l 0xf8000258 0x${rnew}; mw.l 0xf8000004 0x767b; if test x${try_slot} = xb; then if fatload mmc 0:1 0x10000000 image_b.ub; then bootm 0x10000000#conf-b; fi; else if fatload mmc 0:1 0x10000000 image_a.ub; then bootm 0x10000000#conf-1; fi; fi; echo Trial slot ${try_slot} failed - falling back to active_slot ${active_slot}; mw.l 0xf8000008 0xdf0d; else echo Previous trial ${try_slot} rebooted before commit - falling back to ${active_slot}; fi; fi; mw.l 0xf8000258 0x${rlow}; mw.l 0xf8000004 0x767b; if test x${active_slot} = xb; then if fatload mmc 0:1 0x10000000 image_b.ub; then bootm 0x10000000#conf-b; fi; if fatload mmc 0:1 0x10000000 image_a.ub; then bootm 0x10000000#conf-1; fi; else if fatload mmc 0:1 0x10000000 image_a.ub; then bootm 0x10000000#conf-1; fi; if fatload mmc 0:1 0x10000000 image.ub; then bootm 0x10000000#conf-1; fi; fi; echo FIT verification or boot failed - resetting; reset"
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-bsp/u-boot/files/pynq-z1-spl.cfg" <<'PYNQ_MAINLINE_EOF'
CONFIG_DEFAULT_DEVICE_TREE="zynq-pynq-z1-lab"
CONFIG_OF_LIST="zynq-pynq-z1-lab"
# CONFIG_OF_BOARD is not set
CONFIG_SPL=y
CONFIG_SPL_REMAKE_ELF=y
CONFIG_BOOTDELAY=2
CONFIG_LOCALVERSION="-pynq-z1-spl-lab"
CONFIG_ENV_IS_NOWHERE=y
# CONFIG_ENV_IS_IN_FAT is not set
# CONFIG_ENV_IS_IN_NAND is not set
# CONFIG_ENV_IS_IN_SPI_FLASH is not set
# CONFIG_SPI_STACKED_PARALLEL is not set
# CONFIG_ZYNQ_QSPI is not set
# CONFIG_ZYNQ_SPI is not set
# CONFIG_SPL_SPI_LOAD is not set
# CONFIG_SPL_DM_SPI_FLASH is not set
# CONFIG_SPL_SPI_FLASH_SUPPORT is not set
# CONFIG_DM_SPI_FLASH is not set
# CONFIG_SPI_FLASH is not set
# CONFIG_SPI_MEM is not set
# CONFIG_SPL_DM_SPI is not set
# CONFIG_SPL_SPI is not set
# CONFIG_DM_SPI is not set
# CONFIG_SPI is not set
# CONFIG_CMD_SAVEENV is not set
# CONFIG_CMD_FLASH is not set
# CONFIG_CMD_SF is not set
# CONFIG_CMD_SF_TEST is not set
# CONFIG_CMD_NAND is not set
# CONFIG_CMD_NAND_LOCK_UNLOCK is not set
# CONFIG_CMD_MTD is not set
# CONFIG_CMD_MTDPARTS is not set
# CONFIG_CMD_UBI is not set
# CONFIG_CMD_DFU is not set
# CONFIG_CMD_EXT4_WRITE is not set
# CONFIG_MMC_WRITE is not set
# CONFIG_FAT_WRITE is not set
CONFIG_EFI_VARIABLE_NO_STORE=y
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-bsp/u-boot/files/pynq-z1-uboot.cfg" <<'PYNQ_MAINLINE_EOF'
CONFIG_DEFAULT_DEVICE_TREE="zynq-pynq-z1-lab"
CONFIG_OF_LIST="zynq-pynq-z1-lab"
# CONFIG_OF_BOARD is not set
# CONFIG_SPL is not set
CONFIG_BOOTDELAY=-1
CONFIG_BOOTCOMMAND=""
CONFIG_LOCALVERSION="-pynq-z1-lab"
CONFIG_ENV_IS_NOWHERE=y
# CONFIG_ENV_IS_IN_FAT is not set
# CONFIG_ENV_IS_IN_NAND is not set
# CONFIG_ENV_IS_IN_SPI_FLASH is not set
# CONFIG_CMD_SAVEENV is not set
# CONFIG_CMD_FLASH is not set
# CONFIG_CMD_SF is not set
# CONFIG_CMD_SF_TEST is not set
# CONFIG_CMD_NAND is not set
# CONFIG_CMD_NAND_LOCK_UNLOCK is not set
# CONFIG_CMD_MTD is not set
# CONFIG_CMD_MTDPARTS is not set
# CONFIG_CMD_UBI is not set
# CONFIG_CMD_DFU is not set
# CONFIG_CMD_EXT4_WRITE is not set
# CONFIG_MMC_WRITE is not set
# CONFIG_FAT_WRITE is not set
CONFIG_EFI_VARIABLE_NO_STORE=y
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-bsp/u-boot/files/zynq-pynq-z1-lab.dts" <<'PYNQ_MAINLINE_EOF'
// SPDX-License-Identifier: GPL-2.0-only
/dts-v1/;

#include "zynq-7000.dtsi"

/ {
	model = "Digilent PYNQ-Z1 (U-Boot lab)";
	compatible = "digilent,pynq-z1", "xlnx,zynq-7000";

	aliases {
		ethernet0 = &gem0;
		mmc0 = &sdhci0;
		serial0 = &uart0;
	};

	memory@0 {
		device_type = "memory";
		reg = <0x00000000 0x20000000>;
	};

	chosen {
		stdout-path = "serial0:115200n8";
	};
};

&clkc {
	ps-clk-frequency = <50000000>;
};

&uart0 {
	bootph-all;
	status = "okay";
};

&sdhci0 {
	bootph-all;
	status = "okay";
};

&gem0 {
	status = "okay";
	phy-mode = "rgmii-id";
	phy-handle = <&ethernet_phy>;

	ethernet_phy: ethernet-phy@0 {
		reg = <0>;
	};
};
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-bsp/u-boot/pynq-u-boot-lab_2026.01.bb" <<'PYNQ_MAINLINE_EOF'
require recipes-bsp/u-boot/u-boot-xlnx_2026.01-xilinx-v2026.1.bb

SUMMARY = "Experimental U-Boot for PYNQ-Z1, loaded after PS initialization"
COMPATIBLE_MACHINE = "^pynq-z1$"
PROVIDES = "${PN}"

FILESEXTRAPATHS:prepend := "${THISDIR}/files:"
SRC_URI += "file://pynq-z1-uboot.cfg file://zynq-pynq-z1-lab.dts"

UBOOT_MACHINE = "xilinx_zynq_virt_defconfig"
UBOOT_INITIAL_ENV = ""
UBOOTELF_NODTB_BINARY = ""
UBOOT_NODTB_BINARY = ""
UBOOT_DTB_BINARY = ""
UBOOT_SIGN_ENABLE = "0"
UBOOT_FITIMAGE_ENABLE = "0"
SPL_SIGN_ENABLE = "0"

do_prepare_pynq_uboot() {
    install -m 0644 ${WORKDIR}/zynq-pynq-z1-lab.dts ${S}/arch/arm/dts/
    grep -qxF 'dtb-$(CONFIG_ARCH_ZYNQ) += zynq-pynq-z1-lab.dtb' ${S}/arch/arm/dts/Makefile || \
        printf '\ndtb-$(CONFIG_ARCH_ZYNQ) += zynq-pynq-z1-lab.dtb\n' >> ${S}/arch/arm/dts/Makefile
}
addtask prepare_pynq_uboot after do_patch before do_configure

do_deploy() {
    install -d ${DEPLOYDIR}/pynq-z1-uboot-lab
    install -m 0644 ${B}/u-boot.bin ${DEPLOYDIR}/pynq-z1-uboot-lab/
    install -m 0644 ${B}/u-boot.dtb ${DEPLOYDIR}/pynq-z1-uboot-lab/
    install -m 0644 ${B}/u-boot.elf ${DEPLOYDIR}/pynq-z1-uboot-lab/
}
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-bsp/u-boot/pynq-u-boot-spl-lab_2026.01.bb" <<'PYNQ_MAINLINE_EOF'
require recipes-bsp/u-boot/u-boot-xlnx_2026.01-xilinx-v2026.1.bb

SUMMARY = "Experimental U-Boot SPL and U-Boot for PYNQ-Z1"
LICENSE = "GPL-2.0-or-later"
COMPATIBLE_MACHINE = "^pynq-z1$"
PROVIDES = "${PN}"

FILESEXTRAPATHS:prepend := "${THISDIR}/files:"
SRC_URI += "file://pynq-z1-spl.cfg \
    file://zynq-pynq-z1-lab.dts \
    file://gen_ps7_init_pynq_z1.py"

UBOOT_MACHINE = "xilinx_zynq_virt_defconfig"
SPL_BINARY = ""
UBOOT_INITIAL_ENV = ""
UBOOTELF_NODTB_BINARY = ""
UBOOT_NODTB_BINARY = ""
UBOOT_DTB_BINARY = ""
UBOOT_SIGN_ENABLE = "0"
UBOOT_FITIMAGE_ENABLE = "0"
SPL_SIGN_ENABLE = "0"

do_prepare_pynq_spl() {
    install -m 0644 ${WORKDIR}/zynq-pynq-z1-lab.dts ${S}/arch/arm/dts/
    grep -qxF 'dtb-$(CONFIG_ARCH_ZYNQ) += zynq-pynq-z1-lab.dtb' ${S}/arch/arm/dts/Makefile || \
        printf '\ndtb-$(CONFIG_ARCH_ZYNQ) += zynq-pynq-z1-lab.dtb\n' >> ${S}/arch/arm/dts/Makefile
    install -d ${S}/board/xilinx/zynq/zynq-pynq-z1-lab
    PYTHONDONTWRITEBYTECODE=1 python3 ${WORKDIR}/gen_ps7_init_pynq_z1.py --self-test \
        -o ${S}/board/xilinx/zynq/zynq-pynq-z1-lab/ps7_init_gpl.c
}
addtask prepare_pynq_spl after do_patch before do_configure

do_compile:append() {
    grep -A1 '^ *\.text\.ps7_init$' ${B}/spl/u-boot-spl.map | \
        grep -q 'zynq-pynq-z1-lab/ps7_init_gpl\.o' || \
        bbfatal "PYNQ-Z1 SPL did not link ps7_init from zynq-pynq-z1-lab/ps7_init_gpl.o"
    ! grep -q '^CONFIG_ZYNQ_QSPI=y' ${B}/.config || \
        bbfatal "ZYNQ_QSPI remained enabled in PYNQ-Z1 SPL config"
    test -f ${B}/spl/boot.bin || bbfatal "PYNQ-Z1 SPL did not produce spl/boot.bin"
    test -f ${B}/spl/u-boot-spl.elf || bbfatal "PYNQ-Z1 SPL did not produce spl/u-boot-spl.elf"
    test -f ${B}/u-boot.img || bbfatal "PYNQ-Z1 SPL build did not produce u-boot.img"
}

do_deploy() {
    install -d ${DEPLOYDIR}/pynq-z1-spl-lab
    install -m 0644 ${B}/spl/boot.bin ${DEPLOYDIR}/pynq-z1-spl-lab/
    install -m 0644 ${B}/spl/u-boot-spl.elf ${DEPLOYDIR}/pynq-z1-spl-lab/
    install -m 0644 ${B}/spl/u-boot-spl.bin ${DEPLOYDIR}/pynq-z1-spl-lab/
    install -m 0644 ${B}/spl/u-boot-spl.dtb ${DEPLOYDIR}/pynq-z1-spl-lab/
    install -m 0644 ${B}/u-boot.img ${DEPLOYDIR}/pynq-z1-spl-lab/
    install -m 0644 ${B}/u-boot.bin ${DEPLOYDIR}/pynq-z1-spl-lab/
    install -m 0644 ${B}/u-boot.dtb ${DEPLOYDIR}/pynq-z1-spl-lab/
    install -m 0644 ${B}/u-boot.elf ${DEPLOYDIR}/pynq-z1-spl-lab/
}
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-bsp/u-boot/pynq-u-boot-spl-release_2026.01.bb" <<'PYNQ_MAINLINE_EOF'
require recipes-bsp/u-boot/u-boot-xlnx_2026.01-xilinx-v2026.1.bb

SUMMARY = "Hardened U-Boot SPL and Verified Boot U-Boot for PYNQ-Z1 release profile"
LICENSE = "GPL-2.0-or-later"
COMPATIBLE_MACHINE = "^pynq-z1$"
PROVIDES = "${PN}"

DEPENDS += "pynq-fit-keys-native dtc-native u-boot-mkimage-native"

FILESEXTRAPATHS:prepend := "${THISDIR}/files:"
SRC_URI += "file://pynq-z1-spl.cfg \
    file://pynq-z1-spl-release.cfg \
    file://zynq-pynq-z1-lab.dts \
    file://gen_ps7_init_pynq_z1.py"

UBOOT_MACHINE = "xilinx_zynq_virt_defconfig"
SPL_BINARY = ""
UBOOT_INITIAL_ENV = ""
UBOOTELF_NODTB_BINARY = ""
UBOOT_NODTB_BINARY = ""
UBOOT_DTB_BINARY = ""
UBOOT_SIGN_ENABLE = "0"
UBOOT_FITIMAGE_ENABLE = "0"
SPL_SIGN_ENABLE = "0"

do_prepare_pynq_spl[depends] += "pynq-fit-keys-native:do_populate_sysroot"
do_prepare_pynq_spl() {
    install -m 0644 ${WORKDIR}/zynq-pynq-z1-lab.dts ${S}/arch/arm/dts/zynq-pynq-z1-lab.dts
    cat ${STAGING_DATADIR_NATIVE}/pynq-fit-keys/pubkey.dtsi >> ${S}/arch/arm/dts/zynq-pynq-z1-lab.dts
    grep -qxF 'dtb-$(CONFIG_ARCH_ZYNQ) += zynq-pynq-z1-lab.dtb' ${S}/arch/arm/dts/Makefile || \
        printf '\ndtb-$(CONFIG_ARCH_ZYNQ) += zynq-pynq-z1-lab.dtb\n' >> ${S}/arch/arm/dts/Makefile
    install -d ${S}/board/xilinx/zynq/zynq-pynq-z1-lab
    PYTHONDONTWRITEBYTECODE=1 python3 ${WORKDIR}/gen_ps7_init_pynq_z1.py --self-test \
        -o ${S}/board/xilinx/zynq/zynq-pynq-z1-lab/ps7_init_gpl.c
}
addtask prepare_pynq_spl after do_patch before do_configure

do_compile:append() {
    grep -A1 '^ *\.text\.ps7_init$' ${B}/spl/u-boot-spl.map | \
        grep -q 'zynq-pynq-z1-lab/ps7_init_gpl\.o' || \
        bbfatal "PYNQ-Z1 SPL did not link ps7_init from zynq-pynq-z1-lab/ps7_init_gpl.o"
    ! grep -q '^CONFIG_ZYNQ_QSPI=y' ${B}/.config || \
        bbfatal "ZYNQ_QSPI remained enabled in PYNQ-Z1 release SPL config"
    grep -qx 'CONFIG_BOOTDELAY=-2' ${B}/.config || \
        bbfatal "CONFIG_BOOTDELAY=-2 was not enabled in release U-Boot"
    grep -qx 'CONFIG_FIT_SIGNATURE=y' ${B}/.config || \
        bbfatal "CONFIG_FIT_SIGNATURE=y was not enabled in release U-Boot"
    ! grep -q '^CONFIG_LEGACY_IMAGE_FORMAT=y' ${B}/.config || \
        bbfatal "CONFIG_LEGACY_IMAGE_FORMAT remained enabled in release U-Boot"
    dumpimage -T flat_dt -p 1 -o ${B}/verify-uboot-fdt.dtb ${B}/u-boot.img
    test "$(fdtget ${B}/verify-uboot-fdt.dtb /signature/key-pynq-fit required)" = "conf" || \
        bbfatal "u-boot.img control FDT missing /signature/key-pynq-fit required=conf"
}

do_deploy() {
    install -d ${DEPLOYDIR}/pynq-z1-spl-release
    install -m 0644 ${B}/spl/boot.bin ${DEPLOYDIR}/pynq-z1-spl-release/
    install -m 0644 ${B}/spl/u-boot-spl.elf ${DEPLOYDIR}/pynq-z1-spl-release/
    install -m 0644 ${B}/spl/u-boot-spl.bin ${DEPLOYDIR}/pynq-z1-spl-release/
    install -m 0644 ${B}/spl/u-boot-spl.dtb ${DEPLOYDIR}/pynq-z1-spl-release/
    install -m 0644 ${B}/u-boot.img ${DEPLOYDIR}/pynq-z1-spl-release/
    install -m 0644 ${B}/u-boot.bin ${DEPLOYDIR}/pynq-z1-spl-release/
    install -m 0644 ${B}/u-boot.dtb ${DEPLOYDIR}/pynq-z1-spl-release/
    install -m 0644 ${B}/u-boot.elf ${DEPLOYDIR}/pynq-z1-spl-release/
}
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-core/busybox/busybox_%.bbappend" <<'PYNQ_MAINLINE_EOF'
FILESEXTRAPATHS:prepend := "${THISDIR}/files:"

SRC_URI:append:class-target:pynq-z1 = " file://pynq-ntpd.cfg"
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-core/busybox/files/pynq-ntpd.cfg" <<'PYNQ_MAINLINE_EOF'
CONFIG_NTPD=y
# CONFIG_FEATURE_NTPD_SERVER is not set
# CONFIG_FEATURE_NTPD_CONF is not set
# CONFIG_FEATURE_NTP_AUTH is not set
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-core/images/pynq-z1-ab-release-image.bb" <<'PYNQ_MAINLINE_EOF'
require recipes-core/images/pynq-z1-release-image.bb

SUMMARY = "Hardened A/B dual-slot PYNQ-Z1 Verified-Boot release image with persistent data partition"

WKS_FILE = "pynq-z1-ab-sd.wks"
IMAGE_BOOT_FILES = "pynq-z1-spl-release/boot.bin;BOOT.BIN \
    pynq-z1-spl-release/u-boot.img;u-boot.img \
    pynq-z1-fit-signed/image.ub;image_a.ub \
    pynq-z1-fit-signed/image.ub;image_b.ub"
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-core/images/pynq-z1-integrated-image.bb" <<'PYNQ_MAINLINE_EOF'
require recipes-core/images/pynq-z1-mainline-image.bb

SUMMARY = "Experimental PYNQ-Z1 image with generated boot script and FIT"

IMAGE_FSTYPES += "wic"
IMAGE_BOOT_FILES = "pynq-mainline/BOOT.BIN;BOOT.BIN \
    pynq-z1-boot-script/boot.scr;boot.scr pynq-z1-fit-lab/image.ub;image.ub"
do_image_wic[depends] += "pynq-z1-boot-script:do_deploy pynq-z1-fit-lab:do_deploy"
do_image_wic[file-checksums] = "${DEPLOY_DIR_IMAGE}/pynq-mainline/BOOT.BIN:True"
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-core/images/pynq-z1-mainline-image.bb" <<'PYNQ_MAINLINE_EOF'
SUMMARY = "Experimental PYNQ-Z1 image with an upstream Linux kernel"
LICENSE = "MIT"

require recipes-core/images/core-image-minimal.bb

IMAGE_FSTYPES = "ext4 tar.gz"
IMAGE_FEATURES += "ssh-server-dropbear"

IMAGE_ROOTFS_SIZE = "65536"
IMAGE_ROOTFS_EXTRA_SPACE = "16384"
WKS_FILE = "pynq-z1-sd.wks"

IMAGE_INSTALL:append = " os-release chrony chronyc"

IMAGE_BOOT_FILES = "pynq-mainline/BOOT.BIN;BOOT.BIN \
    pynq-mainline/boot.scr;boot.scr pynq-mainline/image.ub;image.ub"
do_image_wic[file-checksums] = "${DEPLOY_DIR_IMAGE}/pynq-mainline/BOOT.BIN:True \
    ${DEPLOY_DIR_IMAGE}/pynq-mainline/boot.scr:True \
    ${DEPLOY_DIR_IMAGE}/pynq-mainline/image.ub:True"
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-core/images/pynq-z1-release-image.bb" <<'PYNQ_MAINLINE_EOF'
require recipes-core/images/pynq-z1-mainline-image.bb

SUMMARY = "Hardened PYNQ-Z1 image without debug-tweaks, with custom SPL, DT overlays and sysctl policy"

IMAGE_FEATURES:remove = "debug-tweaks empty-root-password allow-empty-password allow-root-login serial-autologin-root post-install-logging"

IMAGE_INSTALL:append = " pynq-axi-check-sysfs pynq-axi-led pynq-z1-axi-led-fpga pynq-z1-linux-dtb pynq-hardening pynq-ab-update sudo memtester"

IMAGE_FSTYPES += "wic"
IMAGE_BOOT_FILES = "pynq-z1-spl-release/boot.bin;BOOT.BIN \
    pynq-z1-spl-release/u-boot.img;u-boot.img \
    pynq-z1-fit-signed/image.ub;image.ub"
do_image_wic[depends] += "pynq-u-boot-spl-release:do_deploy \
    pynq-z1-fit-signed:do_deploy"
do_image_wic[file-checksums] = ""

inherit extrausers

EXTRA_USERS_PARAMS = "\
    groupadd -g 1000 pynq; \
    useradd -u 1000 -g 1000 -m -s /bin/sh -p '*' pynq; \
    usermod -p '*' root; \
"

PYNQ_RELEASE_SSH_PUBKEY_FILE ?= ""
do_rootfs[file-checksums] += "${@'${PYNQ_RELEASE_SSH_PUBKEY_FILE}:True' if d.getVar('PYNQ_RELEASE_SSH_PUBKEY_FILE') else ''}"

pynq_configure_release_security() {
    printf '# Disallow root and password logins; allow SSH public-key auth only\nDROPBEAR_EXTRA_ARGS="-w -s -g"\n' \
        > "${IMAGE_ROOTFS}${sysconfdir}/default/dropbear"
    chmod 0700 "${IMAGE_ROOTFS}/home/pynq"

    if [ -n "${PYNQ_RELEASE_SSH_PUBKEY_FILE}" ]; then
        test -r "${PYNQ_RELEASE_SSH_PUBKEY_FILE}" || \
            bbfatal "Unreadable PYNQ_RELEASE_SSH_PUBKEY_FILE: ${PYNQ_RELEASE_SSH_PUBKEY_FILE}"
        op_ids=$(awk -F: '$1 == "pynq" { print $3 ":" $4 }' "${IMAGE_ROOTFS}${sysconfdir}/passwd")
        test -n "$op_ids" || bbfatal "Missing pynq user in /etc/passwd"
        install -d -m 0700 "${IMAGE_ROOTFS}/home/pynq/.ssh"
        install -m 0600 "${PYNQ_RELEASE_SSH_PUBKEY_FILE}" \
            "${IMAGE_ROOTFS}/home/pynq/.ssh/authorized_keys"
        chown -R "$op_ids" "${IMAGE_ROOTFS}/home/pynq/.ssh"
    fi

    if grep -qE '^[^:]*::' "${IMAGE_ROOTFS}${sysconfdir}/passwd"; then
        bbfatal "Empty password field found in /etc/passwd"
    fi
    if [ -e "${IMAGE_ROOTFS}${sysconfdir}/shadow" ]; then
        if grep -qE '^[^:]*::' "${IMAGE_ROOTFS}${sysconfdir}/shadow"; then
            bbfatal "Empty password field found in /etc/shadow"
        fi
        grep -q '^root:\*:' "${IMAGE_ROOTFS}${sysconfdir}/shadow" || \
            bbfatal "root password is not locked with '*' in /etc/shadow"
        grep -q '^pynq:\*:' "${IMAGE_ROOTFS}${sysconfdir}/shadow" || \
            bbfatal "pynq password is not locked with '*' in /etc/shadow"
    fi
    grep -qx 'DROPBEAR_EXTRA_ARGS="-w -s -g"' "${IMAGE_ROOTFS}${sysconfdir}/default/dropbear" || \
        bbfatal "Unexpected /etc/default/dropbear configuration"
    test ! -e "${IMAGE_ROOTFS}${bindir}/pynq-axi-check" || \
        bbfatal "/dev/mem bench tool pynq-axi-check must not be in release image"
    test -x "${IMAGE_ROOTFS}${bindir}/pynq-axi-sysfs-check" || \
        bbfatal "Missing pynq-axi-sysfs-check in release image"
}

ROOTFS_POSTPROCESS_COMMAND:append = "; pynq_configure_release_security;"
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-core/images/pynq-z1-spl-image.bb" <<'PYNQ_MAINLINE_EOF'
require recipes-core/images/pynq-z1-mainline-image.bb

SUMMARY = "Experimental PYNQ-Z1 image with custom SPL, U-Boot, boot script and FIT"

IMAGE_INSTALL:append = " pynq-axi-check pynq-axi-led pynq-z1-axi-led-fpga pynq-z1-linux-dtb"
IMAGE_FSTYPES += "wic"
IMAGE_BOOT_FILES = "pynq-z1-spl-lab/boot.bin;BOOT.BIN \
    pynq-z1-spl-lab/u-boot.img;u-boot.img \
    pynq-z1-boot-script/boot.scr;boot.scr \
    pynq-z1-fit-lab/image.ub;image.ub"
do_image_wic[depends] += "pynq-u-boot-spl-lab:do_deploy \
    pynq-z1-boot-script:do_deploy pynq-z1-fit-lab:do_deploy"
do_image_wic[file-checksums] = ""
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-core/pynq-ab-update/files/pynq-ab-update.c" <<'PYNQ_MAINLINE_EOF'
// SPDX-License-Identifier: MIT
/*
 * Atomic A/B slot manager and updater for PYNQ-Z1 SD Verified Boot.
 *
 * Subcommands:
 *   pynq-ab-update status
 *   pynq-ab-update install <rootfs.ext4> <signed-image.ub>
 *   pynq-ab-update commit
 *   pynq-ab-update rollback
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/fs.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <unistd.h>

#define BOOT_DEV   "/dev/mmcblk0p1"
#define SLOTA_DEV  "/dev/mmcblk0p2"
#define SLOTB_DEV  "/dev/mmcblk0p3"
#define BOOT_MNT   "/run/pynq-ab-boot"
#define CHUNK_SZ   (1024 * 1024)

struct uenv_state {
    char ethaddr[64];
    char active_slot;
    char try_slot;
};

static char detect_booted_slot(void)
{
    char cmdline[1024];
    int fd = open("/proc/cmdline", O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        perror("open /proc/cmdline");
        exit(1);
    }
    ssize_t n = read(fd, cmdline, sizeof(cmdline) - 1);
    close(fd);
    if (n <= 0) {
        fprintf(stderr, "Empty /proc/cmdline\n");
        exit(1);
    }
    cmdline[n] = '\0';
    if (strstr(cmdline, "root=/dev/mmcblk0p2") != NULL)
        return 'a';
    if (strstr(cmdline, "root=/dev/mmcblk0p3") != NULL)
        return 'b';
    fprintf(stderr, "Unsupported root= in /proc/cmdline: %s", cmdline);
    exit(1);
}

static void parse_uenv(const char *path, struct uenv_state *st)
{
    memset(st, 0, sizeof(*st));
    st->active_slot = 'a';
    st->try_slot = '\0';

    FILE *fp = fopen(path, "re");
    if (!fp)
        return;

    char line[256];
    while (fgets(line, sizeof(line), fp) != NULL) {
        size_t len = strcspn(line, "\r\n");
        line[len] = '\0';
        if (strncmp(line, "board_ethaddr=", 14) == 0) {
            snprintf(st->ethaddr, sizeof(st->ethaddr), "%s", line + 14);
        } else if (strncmp(line, "active_slot=", 12) == 0) {
            if (line[12] == 'a' || line[12] == 'b')
                st->active_slot = line[12];
        } else if (strncmp(line, "try_slot=", 9) == 0) {
            if (line[9] == 'a' || line[9] == 'b')
                st->try_slot = line[9];
        }
    }
    fclose(fp);
}

static void write_uenv_atomic(const char *mnt_dir, const struct uenv_state *st)
{
    char tmp_path[256], dst_path[256], buf[256];
    snprintf(tmp_path, sizeof(tmp_path), "%s/uEnv.txt.tmp", mnt_dir);
    snprintf(dst_path, sizeof(dst_path), "%s/uEnv.txt", mnt_dir);

    int n = 0;
    if (st->ethaddr[0] != '\0')
        n += snprintf(buf + n, sizeof(buf) - (size_t)n, "board_ethaddr=%s\n", st->ethaddr);
    n += snprintf(buf + n, sizeof(buf) - (size_t)n, "active_slot=%c\n", st->active_slot);
    if (st->try_slot == 'a' || st->try_slot == 'b')
        n += snprintf(buf + n, sizeof(buf) - (size_t)n, "try_slot=%c\n", st->try_slot);

    int fd = open(tmp_path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd < 0) {
        perror("open uEnv.txt.tmp");
        exit(1);
    }
    if (write(fd, buf, (size_t)n) != n || fsync(fd) != 0) {
        perror("write/fsync uEnv.txt.tmp");
        close(fd);
        exit(1);
    }
    close(fd);

    if (rename(tmp_path, dst_path) != 0) {
        perror("rename uEnv.txt");
        exit(1);
    }
    int dfd = open(mnt_dir, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (dfd >= 0) {
        fsync(dfd);
        close(dfd);
    }
}

static void mount_boot(int rw)
{
    if (mkdir(BOOT_MNT, 0700) != 0 && errno != EEXIST) {
        perror("mkdir " BOOT_MNT);
        exit(1);
    }

    FILE *fp = fopen("/proc/mounts", "re");
    if (fp) {
        char dev[128], mnt[256], fstype[64], opts[256];
        while (fscanf(fp, "%127s %255s %63s %255s %*d %*d", dev, mnt, fstype, opts) == 4) {
            if (strcmp(dev, BOOT_DEV) == 0) {
                fclose(fp);
                if (rw && strncmp(opts, "ro,", 3) == 0) {
                    if (mount(BOOT_DEV, mnt, NULL, MS_REMOUNT, NULL) != 0) {
                        perror("remount rw " BOOT_DEV);
                        exit(1);
                    }
                }
                if (mount(mnt, BOOT_MNT, NULL, MS_BIND, NULL) != 0) {
                    perror("bind mount " BOOT_MNT);
                    exit(1);
                }
                return;
            }
        }
        fclose(fp);
    }

    unsigned long flags = MS_NOEXEC | MS_NOSUID | MS_NODEV | (rw ? 0UL : MS_RDONLY);
    if (mount(BOOT_DEV, BOOT_MNT, "vfat", flags, NULL) != 0) {
        perror("mount " BOOT_DEV);
        exit(1);
    }
}

static void umount_boot(void)
{
    sync();
    if (umount(BOOT_MNT) != 0) {
        perror("umount " BOOT_MNT);
        exit(1);
    }
}

static void validate_ext4_and_fit(int ext4_fd, uint64_t ext4_sz, int fit_fd, uint64_t fit_sz, uint64_t part_sz)
{
    uint8_t sb[2];
    if (ext4_sz < 2048 || ext4_sz > part_sz) {
        fprintf(stderr, "Invalid ext4 size %llu (partition %llu)\n",
                (unsigned long long)ext4_sz, (unsigned long long)part_sz);
        exit(1);
    }
    if (pread(ext4_fd, sb, 2, 0x438) != 2 || sb[0] != 0x53 || sb[1] != 0xEF) {
        fprintf(stderr, "Input rootfs image is missing ext4 magic (0xEF53)\n");
        exit(1);
    }

    if (fit_sz < 4096 || fit_sz > (32ULL * 1024ULL * 1024ULL)) {
        fprintf(stderr, "Invalid FIT image size %llu\n", (unsigned long long)fit_sz);
        exit(1);
    }
    uint8_t *fit_buf = malloc((size_t)fit_sz);
    if (!fit_buf) {
        perror("malloc fit_buf");
        exit(1);
    }
    if (pread(fit_fd, fit_buf, (size_t)fit_sz, 0) != (ssize_t)fit_sz) {
        perror("pread fit");
        free(fit_buf);
        exit(1);
    }
    if (fit_buf[0] != 0xD0 || fit_buf[1] != 0x0D || fit_buf[2] != 0xFE || fit_buf[3] != 0xED) {
        fprintf(stderr, "Input FIT image is missing FDT magic (0xD00DFEED)\n");
        free(fit_buf);
        exit(1);
    }
    if (memmem(fit_buf, (size_t)fit_sz, "sha256,rsa2048", 14) == NULL) {
        fprintf(stderr, "Refusing unsigned FIT image (missing sha256,rsa2048 signature)\n");
        free(fit_buf);
        exit(1);
    }
    free(fit_buf);
}

static void copy_and_verify_stream(int src_fd, uint64_t sz, int dst_fd, int is_blk, const char *label)
{
    uint8_t *buf_a = malloc(CHUNK_SZ);
    uint8_t *buf_b = malloc(CHUNK_SZ);
    if (!buf_a || !buf_b) {
        perror("malloc");
        exit(1);
    }

    uint64_t off = 0;
    while (off < sz) {
        size_t chunk = (sz - off > CHUNK_SZ) ? CHUNK_SZ : (size_t)(sz - off);
        if (pread(src_fd, buf_a, chunk, (off_t)off) != (ssize_t)chunk) {
            perror("pread src");
            exit(1);
        }
        if (pwrite(dst_fd, buf_a, chunk, (off_t)off) != (ssize_t)chunk) {
            perror("pwrite dst");
            exit(1);
        }
        off += chunk;
    }
    if (fsync(dst_fd) != 0) {
        perror("fsync dst");
        exit(1);
    }
    if (is_blk) {
        (void)ioctl(dst_fd, BLKFLSBUF, 0);
    }
    (void)posix_fadvise(dst_fd, 0, 0, POSIX_FADV_DONTNEED);

    off = 0;
    while (off < sz) {
        size_t chunk = (sz - off > CHUNK_SZ) ? CHUNK_SZ : (size_t)(sz - off);
        if (pread(src_fd, buf_a, chunk, (off_t)off) != (ssize_t)chunk ||
            pread(dst_fd, buf_b, chunk, (off_t)off) != (ssize_t)chunk) {
            perror("pread verify");
            exit(1);
        }
        if (memcmp(buf_a, buf_b, chunk) != 0) {
            fprintf(stderr, "Read-back verification mismatch on %s at offset %llu!\n",
                    label, (unsigned long long)off);
            exit(1);
        }
        off += chunk;
    }
    free(buf_a);
    free(buf_b);
}

static int slot_target_is_bootable(const char *blk_dev, const char *fit_path)
{
    uint8_t sb[2];
    int pfd = open(blk_dev, O_RDONLY | O_CLOEXEC);
    if (pfd < 0)
        return 0;
    int ok_ext4 = (pread(pfd, sb, 2, 0x438) == 2 && sb[0] == 0x53 && sb[1] == 0xEF);
    close(pfd);
    if (!ok_ext4)
        return 0;

    uint8_t hdr[4];
    int ffd = open(fit_path, O_RDONLY | O_CLOEXEC);
    if (ffd < 0)
        return 0;
    int ok_fit = (pread(ffd, hdr, 4, 0) == 4 &&
                  hdr[0] == 0xD0 && hdr[1] == 0x0D && hdr[2] == 0xFE && hdr[3] == 0xED);
    close(ffd);
    return ok_fit;
}

int main(int argc, char **argv)
{
    if (geteuid() != 0) {
        fprintf(stderr, "pynq-ab-update must run as root (via sudo)\n");
        return 1;
    }
    if (argc < 2) {
        fprintf(stderr, "Usage: %s {status|install <rootfs.ext4> <image.ub>|commit|rollback}\n", argv[0]);
        return 2;
    }

    char booted = detect_booted_slot();
    char inactive = (booted == 'a') ? 'b' : 'a';
    const char *inactive_dev = (inactive == 'b') ? SLOTB_DEV : SLOTA_DEV;

    if (strcmp(argv[1], "status") == 0) {
        struct uenv_state st;
        mount_boot(0);
        parse_uenv(BOOT_MNT "/uEnv.txt", &st);
        umount_boot();
        printf("booted_slot=%c inactive_slot=%c active_slot=%c try_slot=%s\n",
               booted, inactive, st.active_slot,
               st.try_slot ? (st.try_slot == 'a' ? "a" : "b") : "none");
        return 0;
    }

    if (strcmp(argv[1], "install") == 0) {
        if (argc != 4) {
            fprintf(stderr, "Usage: %s install <rootfs.ext4> <signed-image.ub>\n", argv[0]);
            return 2;
        }
        int efd = open(argv[2], O_RDONLY | O_CLOEXEC);
        int ffd = open(argv[3], O_RDONLY | O_CLOEXEC);
        if (efd < 0 || ffd < 0) {
            perror("open update inputs");
            return 1;
        }
        struct stat est, fst;
        if (fstat(efd, &est) != 0 || fstat(ffd, &fst) != 0 ||
            !S_ISREG(est.st_mode) || !S_ISREG(fst.st_mode)) {
            fprintf(stderr, "Update inputs must be regular files\n");
            return 1;
        }

        mount_boot(0);
        struct uenv_state pre_st;
        parse_uenv(BOOT_MNT "/uEnv.txt", &pre_st);
        umount_boot();
        if (pre_st.try_slot != '\0' || pre_st.active_slot != booted) {
            fprintf(stderr, "Refusing install while try_slot=%c or active_slot=%c != booted_slot=%c (run commit or rollback first)\n",
                    pre_st.try_slot ? pre_st.try_slot : '-', pre_st.active_slot, booted);
            return 1;
        }

        int pfd = open(inactive_dev, O_RDWR | O_CLOEXEC);
        if (pfd < 0) {
            perror(inactive_dev);
            return 1;
        }
        uint64_t part_sz = 0;
        if (ioctl(pfd, BLKGETSIZE64, &part_sz) != 0) {
            perror("BLKGETSIZE64");
            return 1;
        }

        validate_ext4_and_fit(efd, (uint64_t)est.st_size, ffd, (uint64_t)fst.st_size, part_sz);
        copy_and_verify_stream(efd, (uint64_t)est.st_size, pfd, 1, inactive_dev);
        close(pfd);
        close(efd);

        mount_boot(1);
        struct uenv_state st;
        parse_uenv(BOOT_MNT "/uEnv.txt", &st);

        char fit_tmp[256], fit_dst[256];
        snprintf(fit_tmp, sizeof(fit_tmp), "%s/image_%c.ub.tmp", BOOT_MNT, inactive);
        snprintf(fit_dst, sizeof(fit_dst), "%s/image_%c.ub", BOOT_MNT, inactive);
        int bfd = open(fit_tmp, O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
        if (bfd < 0) {
            perror(fit_tmp);
            umount_boot();
            return 1;
        }
        copy_and_verify_stream(ffd, (uint64_t)fst.st_size, bfd, 0, fit_tmp);
        close(bfd);
        close(ffd);
        if (rename(fit_tmp, fit_dst) != 0) {
            perror("rename FIT");
            umount_boot();
            return 1;
        }

        st.active_slot = booted;
        st.try_slot = inactive;
        write_uenv_atomic(BOOT_MNT, &st);
        umount_boot();
        printf("Staged verified update into slot %c (%s + image_%c.ub); reboot to trial-boot\n",
               inactive, inactive_dev, inactive);
        return 0;
    }

    if (strcmp(argv[1], "commit") == 0) {
        mount_boot(1);
        struct uenv_state st;
        parse_uenv(BOOT_MNT "/uEnv.txt", &st);
        if (st.try_slot != '\0' && st.try_slot != booted) {
            umount_boot();
            fprintf(stderr, "Cannot commit: booted_slot=%c does not match pending try_slot=%c\n",
                    booted, st.try_slot);
            return 1;
        }
        st.active_slot = booted;
        st.try_slot = '\0';
        write_uenv_atomic(BOOT_MNT, &st);
        umount_boot();
        printf("Committed slot %c as active_slot\n", booted);
        return 0;
    }

    if (strcmp(argv[1], "rollback") == 0) {
        mount_boot(1);
        struct uenv_state st;
        parse_uenv(BOOT_MNT "/uEnv.txt", &st);
        if (st.try_slot != '\0' && booted == st.active_slot) {
            char cleared = st.try_slot;
            st.try_slot = '\0';
            write_uenv_atomic(BOOT_MNT, &st);
            umount_boot();
            printf("Cleared failed pending try_slot=%c; keeping active_slot=%c\n", cleared, booted);
            return 0;
        }
        char target_fit[256];
        snprintf(target_fit, sizeof(target_fit), "%s/image_%c.ub", BOOT_MNT, inactive);
        if (!slot_target_is_bootable(inactive_dev, target_fit)) {
            umount_boot();
            fprintf(stderr, "Refusing rollback: target slot %c (%s / image_%c.ub) is not provisioned\n",
                    inactive, inactive_dev, inactive);
            return 1;
        }
        st.active_slot = inactive;
        st.try_slot = '\0';
        write_uenv_atomic(BOOT_MNT, &st);
        umount_boot();
        printf("Set active_slot=%c for rollback on next reboot\n", inactive);
        return 0;
    }

    fprintf(stderr, "Unknown subcommand: %s\n", argv[1]);
    return 2;
}
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-core/pynq-ab-update/pynq-ab-update_1.0.bb" <<'PYNQ_MAINLINE_EOF'
SUMMARY = "Atomic A/B slot manager and Verified-Boot updater for PYNQ-Z1"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"

SRC_URI = "file://pynq-ab-update.c"
S = "${WORKDIR}"

do_compile() {
    ${CC} ${CFLAGS} ${LDFLAGS} -O2 -Wall -Wextra \
        ${WORKDIR}/pynq-ab-update.c -o ${B}/pynq-ab-update
}

do_install() {
    install -Dm 0755 ${B}/pynq-ab-update ${D}${sbindir}/pynq-ab-update
}
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-core/pynq-axi-check/files/pynq-axi-check.c" <<'PYNQ_MAINLINE_EOF'
// SPDX-License-Identifier: MIT
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#define SLCR_FPGA_RST_CTRL 0xF8000240UL
#define SLCR_LVL_SHFTR_EN  0xF8000900UL
#define AXI_LED_BASE       0x40000000UL
#define AXI_ID_EXPECTED    0x50594E31UL

static uint32_t mmio_read(int fd, off_t phys)
{
    off_t page = phys & ~0xFFFL;
    off_t off  = phys &  0xFFFL;
    volatile uint8_t *map = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd, page);
    if (map == MAP_FAILED) {
        perror("mmap");
        exit(2);
    }
    uint32_t v = *(volatile uint32_t *)(map + off);
    munmap((void *)map, 4096);
    return v;
}

static void mmio_write(int fd, off_t phys, uint32_t val)
{
    off_t page = phys & ~0xFFFL;
    off_t off  = phys &  0xFFFL;
    volatile uint8_t *map = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd, page);
    if (map == MAP_FAILED) {
        perror("mmap");
        exit(2);
    }
    *(volatile uint32_t *)(map + off) = val;
    munmap((void *)map, 4096);
}

int main(int argc, char **argv)
{
    int fd = open("/dev/mem", O_RDWR | O_SYNC);
    if (fd < 0) {
        perror("open /dev/mem");
        return 1;
    }

    if (argc == 3 && strcmp(argv[1], "--leds") == 0) {
        uint32_t mask = (uint32_t)strtoul(argv[2], NULL, 0) & 0xFU;
        mmio_write(fd, AXI_LED_BASE + 0x04, 0xF0U | mask);
        printf("CTRL_REG=0x%02X STATUS_REG=0x%03X\n",
               mmio_read(fd, AXI_LED_BASE + 0x04),
               mmio_read(fd, AXI_LED_BASE + 0x08));
        close(fd);
        return 0;
    }

    uint32_t lvl = mmio_read(fd, SLCR_LVL_SHFTR_EN);
    uint32_t rst = mmio_read(fd, SLCR_FPGA_RST_CTRL);
    printf("SLCR.LVL_SHFTR_EN  (0xF8000900) = 0x%08X\n", lvl);
    printf("SLCR.FPGA_RST_CTRL (0xF8000240) = 0x%08X\n", rst);
    if (lvl != 0xFU || rst != 0x0U) {
        fprintf(stderr, "PL->PS AXI bridge is isolated (set pl_enable_axi=1 with PS7 bitstream)\n");
        close(fd);
        return 1;
    }

    uint32_t id = mmio_read(fd, AXI_LED_BASE + 0x00);
    printf("AXI ID_REG         (0x40000000) = 0x%08X ('%c%c%c%c')\n",
           id, (id >> 24) & 0xFF, (id >> 16) & 0xFF, (id >> 8) & 0xFF, id & 0xFF);
    if (id != AXI_ID_EXPECTED) {
        fprintf(stderr, "ID_REG mismatch!\n");
        close(fd);
        return 1;
    }

    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    uint32_t c0 = mmio_read(fd, AXI_LED_BASE + 0x0C);
    usleep(200000);
    uint32_t c1 = mmio_read(fd, AXI_LED_BASE + 0x0C);
    clock_gettime(CLOCK_MONOTONIC, &t1);
    double dt = (t1.tv_sec - t0.tv_sec) + (t1.tv_nsec - t0.tv_nsec) * 1e-9;
    uint32_t dc = c1 - c0;
    double mhz = (dc / dt) / 1e6;
    printf("AXI COUNT_REG      (0x4000000C) : +%u cycles in %.4f s -> %.2f MHz\n", dc, dt, mhz);
    if (mhz < 95.0 || mhz > 105.0) {
        fprintf(stderr, "Unexpected FCLK0 frequency!\n");
        close(fd);
        return 1;
    }

    mmio_write(fd, AXI_LED_BASE + 0x10, 0xDEADBEEFU);
    uint32_t s1 = mmio_read(fd, AXI_LED_BASE + 0x10);
    mmio_write(fd, AXI_LED_BASE + 0x10, 0x12345678U);
    uint32_t s2 = mmio_read(fd, AXI_LED_BASE + 0x10);
    volatile uint8_t *axi_map = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd, AXI_LED_BASE);
    if (axi_map == MAP_FAILED) {
        perror("mmap AXI_LED_BASE");
        close(fd);
        return 2;
    }
    *(volatile uint8_t *)(axi_map + 0x11) = 0xAAU;
    uint32_t s3 = *(volatile uint32_t *)(axi_map + 0x10);
    *(volatile uint16_t *)(axi_map + 0x12) = 0xCAFEU;
    uint32_t s4 = *(volatile uint32_t *)(axi_map + 0x10);
    printf("AXI SCRATCH_REG    (0x40000010) : 0x%08X -> 0x%08X -> byte WSTRB 0x%08X -> half WSTRB 0x%08X\n",
           s1, s2, s3, s4);
    if (s1 != 0xDEADBEEFU || s2 != 0x12345678U || s3 != 0x1234AA78U || s4 != 0xCAFEAA78U) {
        munmap((void *)axi_map, 4096);
        close(fd);
        return 1;
    }

    mmio_write(fd, AXI_LED_BASE + 0x04, 0x000000FAU);
    uint32_t st_a = mmio_read(fd, AXI_LED_BASE + 0x08);
    uint32_t b0 = 0, b1 = 0;
#ifdef __arm__
    {
        const volatile uint32_t *burst_ptr = (const volatile uint32_t *)axi_map;
        register uint32_t r_b0 __asm__("r2");
        register uint32_t r_b1 __asm__("r3");
        __asm__ volatile ("ldmia %2, {%0, %1}" : "=r"(r_b0), "=r"(r_b1) : "r"(burst_ptr) : "memory");
        b0 = r_b0;
        b1 = r_b1;
    }
#else
    b0 = *(volatile uint32_t *)(axi_map + 0x00);
    b1 = *(volatile uint32_t *)(axi_map + 0x04);
#endif
    munmap((void *)axi_map, 4096);
    printf("AXI BURST LDMIA    (0x40000000) : [0]=0x%08X [1]=0x%08X\n", b0, b1);
    if (b0 != AXI_ID_EXPECTED || b1 != 0x000000FAU) {
        close(fd);
        return 1;
    }

    mmio_write(fd, AXI_LED_BASE + 0x04, 0x000000F5U);
    uint32_t st_b = mmio_read(fd, AXI_LED_BASE + 0x08);
    mmio_write(fd, AXI_LED_BASE + 0x04, 0x00000000U);
    printf("AXI STATUS_REG     (0x40000008) : CTRL=0xFA -> 0x%03X (leds=%X, sw=%X, btns=%X); CTRL=0xF5 -> 0x%03X (leds=%X)\n",
           st_a, st_a & 0xF, (st_a >> 4) & 0x3, (st_a >> 6) & 0xF, st_b, st_b & 0xF);
    if ((st_a & 0xF) != 0xA || (st_b & 0xF) != 0x5) {
        close(fd);
        return 1;
    }

    printf("PASS: Real-silicon PS<->PL M_AXI_GP0 AXI3 peripheral verified!\n");
    close(fd);
    return 0;
}
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-core/pynq-axi-check/files/pynq-axi-sysfs-check.c" <<'PYNQ_MAINLINE_EOF'
// SPDX-License-Identifier: MIT
/*
 * Userspace verification tool for the PYNQ-Z1 OpenXC7 M_AXI_GP0 kernel driver.
 * Uses only sysfs, Linux LED class, and /proc/iomem (no /dev/mem access).
 */
#include <fcntl.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define DEV_DIR  "/sys/bus/platform/devices/40000000.axi-led-ctrl"
#define FPGA_ST  "/sys/class/fpga_manager/fpga0/state"
#define IOMEM    "/proc/iomem"
#define PROC_IRQ "/proc/interrupts"

static void read_text(const char *path, char *buf, size_t cap)
{
    int fd = open(path, O_RDONLY);
    if (fd < 0) {
        perror(path);
        exit(1);
    }
    size_t total = 0;
    while (total + 1 < cap) {
        ssize_t n = read(fd, buf + total, cap - 1 - total);
        if (n < 0) {
            perror(path);
            close(fd);
            exit(1);
        }
        if (n == 0) {
            break;
        }
        total += (size_t)n;
    }
    close(fd);
    buf[total] = '\0';
    while (total > 0 && (buf[total - 1] == '\n' || buf[total - 1] == '\r')) {
        buf[--total] = '\0';
    }
}

static void write_text(const char *path, const char *val)
{
    int fd = open(path, O_WRONLY);
    if (fd < 0) {
        perror(path);
        exit(1);
    }
    size_t len = strlen(val);
    if (write(fd, val, len) != (ssize_t)len) {
        perror(path);
        close(fd);
        exit(1);
    }
    close(fd);
}

static uint32_t read_u32(const char *path)
{
    char buf[64];
    read_text(path, buf, sizeof(buf));
    return (uint32_t)strtoul(buf, NULL, 0);
}

static void set_leds_mask(uint32_t mask)
{
    for (unsigned int i = 0; i < 4; i++) {
        char path[96];
        snprintf(path, sizeof(path), "/sys/class/leds/pynq-z1:green:ld%u/brightness", i);
        write_text(path, ((mask >> i) & 1U) ? "1" : "0");
    }
}

int main(void)
{
    char buf[32768];

    read_text(FPGA_ST, buf, sizeof(buf));
    printf("fpga_manager state : %s\n", buf);
    if (strcmp(buf, "operating") != 0) {
        fprintf(stderr, "Expected fpga0 state 'operating'\n");
        return 1;
    }

    read_text(IOMEM, buf, sizeof(buf));
    if (strstr(buf, "40000000-40000fff : 40000000.axi-led-ctrl") == NULL) {
        fprintf(stderr, "Missing 40000000-40000fff region in /proc/iomem\n");
        return 1;
    }
    printf("/proc/iomem claim  : 40000000-40000fff : 40000000.axi-led-ctrl\n");

    read_text(DEV_DIR "/device_id", buf, sizeof(buf));
    printf("sysfs device_id    : %s\n", buf);
    if (strcmp(buf, "0x50594e31 (PYN1)") != 0) {
        fprintf(stderr, "Unexpected device_id\n");
        return 1;
    }

    uint32_t fclk_hz = read_u32(DEV_DIR "/fclk_hz");
    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    uint32_t c0 = read_u32(DEV_DIR "/cycle_count");
    usleep(200000);
    uint32_t c1 = read_u32(DEV_DIR "/cycle_count");
    clock_gettime(CLOCK_MONOTONIC, &t1);
    double dt = (t1.tv_sec - t0.tv_sec) + (t1.tv_nsec - t0.tv_nsec) * 1e-9;
    uint32_t dc = c1 - c0;
    double mhz = (dc / dt) / 1e6;
    printf("CCF fclk_hz / meas : %u Hz / +%u cycles in %.4f s -> %.2f MHz\n",
           fclk_hz, dc, dt, mhz);
    if (fclk_hz != 100000000U || mhz < 95.0 || mhz > 105.0) {
        fprintf(stderr, "Clock verification failed\n");
        return 1;
    }

    write_text(DEV_DIR "/scratch", "0xdeadbeef");
    uint32_t s1 = read_u32(DEV_DIR "/scratch");
    write_text(DEV_DIR "/scratch", "0x12345678");
    uint32_t s2 = read_u32(DEV_DIR "/scratch");
    printf("sysfs scratch      : 0x%08X then 0x%08X\n", s1, s2);
    if (s1 != 0xDEADBEEFU || s2 != 0x12345678U) {
        fprintf(stderr, "Scratch verification failed\n");
        return 1;
    }

    set_leds_mask(0xAU);
    uint32_t l_a = read_u32(DEV_DIR "/led_state");
    set_leds_mask(0x5U);
    uint32_t l_b = read_u32(DEV_DIR "/led_state");
    uint32_t sw  = read_u32(DEV_DIR "/switches");
    uint32_t btn = read_u32(DEV_DIR "/buttons");
    write_text(DEV_DIR "/led_hw_mode", "0xf");
    uint32_t hw_m = read_u32(DEV_DIR "/led_hw_mode");
    printf("Linux LEDs / inputs: mask=0xA->0x%X, mask=0x5->0x%X, hw_mode=0x%X, sw=0x%X, btns=0x%X\n",
           l_a, l_b, hw_m, sw, btn);
    if (l_a != 0xAU || l_b != 0x5U || hw_m != 0xFU) {
        fprintf(stderr, "LED class verification failed\n");
        return 1;
    }

    read_text(PROC_IRQ, buf, sizeof(buf));
    if (strstr(buf, "40000000.axi-led-ctrl") == NULL) {
        fprintf(stderr, "Missing 40000000.axi-led-ctrl registration in /proc/interrupts\n");
        return 1;
    }

    write_text(DEV_DIR "/irq_enable", "0x7f");
    int pfd = open(DEV_DIR "/irq_count", O_RDONLY);
    if (pfd < 0) {
        perror(DEV_DIR "/irq_count");
        return 1;
    }
    char ibuf[64];
    ssize_t rn = read(pfd, ibuf, sizeof(ibuf) - 1);
    if (rn <= 0) {
        close(pfd);
        fprintf(stderr, "Initial irq_count read failed\n");
        return 1;
    }
    ibuf[rn] = '\0';
    uint32_t c_before = (uint32_t)strtoul(ibuf, NULL, 0);

    write_text(DEV_DIR "/irq_trigger", "0x40");

    struct pollfd fds = { .fd = pfd, .events = POLLPRI | POLLERR };
    int pr = poll(&fds, 1, 500);
    lseek(pfd, 0, SEEK_SET);
    rn = read(pfd, ibuf, sizeof(ibuf) - 1);
    close(pfd);
    if (pr <= 0 || !(fds.revents & POLLPRI) || rn <= 0) {
        fprintf(stderr, "PL->PS IRQ_F2P poll/delivery failed (pr=%d revents=0x%x)\n",
                pr, fds.revents);
        return 1;
    }
    ibuf[rn] = '\0';
    uint32_t c_after = (uint32_t)strtoul(ibuf, NULL, 0);
    uint32_t last_ev = read_u32(DEV_DIR "/irq_last_events");
    printf("PL->PS IRQ_F2P     : irq_count %u -> %u, last_events=0x%02X, poll=POLLPRI\n",
           c_before, c_after, last_ev);
    if (c_after < c_before + 1U || (last_ev & 0x40U) == 0U) {
        fprintf(stderr, "PL->PS IRQ_F2P count/event mismatch\n");
        return 1;
    }

    printf("PASS: Kernel driver + DT overlay + IRQ_F2P verified via sysfs/LED class (no /dev/mem)!\n");
    return 0;
}
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-core/pynq-axi-check/pynq-axi-check_1.0.bb" <<'PYNQ_MAINLINE_EOF'
SUMMARY = "Diagnostic tool for the experimental PYNQ-Z1 OpenXC7 M_AXI_GP0 peripheral"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"

SRC_URI = "file://pynq-axi-check.c \
    file://pynq-axi-sysfs-check.c"
S = "${WORKDIR}"

do_compile() {
    ${CC} ${CFLAGS} ${LDFLAGS} -O2 -Wall -Wextra \
        ${WORKDIR}/pynq-axi-check.c -o ${B}/pynq-axi-check
    ${CC} ${CFLAGS} ${LDFLAGS} -O2 -Wall -Wextra \
        ${WORKDIR}/pynq-axi-sysfs-check.c -o ${B}/pynq-axi-sysfs-check
}

PACKAGES =+ "${PN}-sysfs"
FILES:${PN}-sysfs = "${bindir}/pynq-axi-sysfs-check"
RDEPENDS:${PN} += "${PN}-sysfs"

do_install() {
    install -Dm 0755 ${B}/pynq-axi-check ${D}${bindir}/pynq-axi-check
    install -Dm 0755 ${B}/pynq-axi-sysfs-check ${D}${bindir}/pynq-axi-sysfs-check
}
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-core/pynq-hardening/files/90-pynq-hardening.conf" <<'PYNQ_MAINLINE_EOF'
# Kernel and IPv4 hardening defaults for PYNQ-Z1 release profile
kernel.dmesg_restrict = 1
kernel.kptr_restrict = 2
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv4.icmp_echo_ignore_broadcasts = 1
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-core/pynq-hardening/files/pynq-operator.sudoers" <<'PYNQ_MAINLINE_EOF'
Defaults env_reset
Defaults secure_path="/usr/sbin:/usr/bin:/sbin:/bin"
pynq ALL=(root) NOPASSWD: /usr/sbin/pynq-ab-update, /sbin/modprobe pynq-fpga-ovl, /sbin/rmmod pynq-fpga-ovl, /sbin/rmmod pynq-axi-led, /sbin/reboot
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-core/pynq-hardening/files/pynq-sysctl" <<'PYNQ_MAINLINE_EOF'
#!/bin/sh
### BEGIN INIT INFO
# Provides:          pynq-sysctl
# Required-Start:    mountvirtfs
# Required-Stop:
# Default-Start:     S
# Default-Stop:
# Short-Description: Apply PYNQ-Z1 kernel and network hardening sysctls
### END INIT INFO

CONF="/etc/sysctl.d/90-pynq-hardening.conf"

case "$1" in
    start|restart|reload)
        test -r "$CONF" || exit 1
        /sbin/sysctl -q -p "$CONF"
        ;;
    stop)
        exit 0
        ;;
    *)
        echo "Usage: $0 {start|stop|restart|reload}" >&2
        exit 1
        ;;
esac
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-core/pynq-hardening/pynq-hardening_1.0.bb" <<'PYNQ_MAINLINE_EOF'
SUMMARY = "SysVinit kernel and network sysctl hardening for PYNQ-Z1 release profile"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"

SRC_URI = "file://90-pynq-hardening.conf \
    file://pynq-sysctl \
    file://pynq-operator.sudoers"

S = "${WORKDIR}"

inherit update-rc.d

INITSCRIPT_NAME = "pynq-sysctl"
INITSCRIPT_PARAMS = "start 38 S ."

CONFFILES:${PN} = "${sysconfdir}/sysctl.d/90-pynq-hardening.conf \
    ${sysconfdir}/sudoers.d/pynq-operator"

do_install() {
    install -Dm 0644 ${WORKDIR}/90-pynq-hardening.conf \
        ${D}${sysconfdir}/sysctl.d/90-pynq-hardening.conf
    install -Dm 0755 ${WORKDIR}/pynq-sysctl \
        ${D}${sysconfdir}/init.d/pynq-sysctl
    install -d -m 0750 ${D}${sysconfdir}/sudoers.d
    install -m 0440 ${WORKDIR}/pynq-operator.sudoers \
        ${D}${sysconfdir}/sudoers.d/pynq-operator
}
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-core/pynq-ntpd/files/pynq-ntpd" <<'PYNQ_MAINLINE_EOF'
#!/bin/sh

### BEGIN INIT INFO
# Provides:          pynq-ntpd
# Required-Start:    $network
# Required-Stop:
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: Start the PYNQ-Z1 NTP client
### END INIT INFO

DAEMON=${DAEMON:-/usr/sbin/ntpd}
PIDFILE=${PIDFILE:-/run/pynq-ntpd.pid}
DEFAULTS=${DEFAULTS:-/etc/default/pynq-ntpd}

case "$1" in
    start)
        test -x "$DAEMON" || exit 1
        test -r "$DEFAULTS" || exit 1
        # shellcheck source=/dev/null
        . "$DEFAULTS"
        test -n "$NTPD_SERVERS" || exit 1
        set -f
        set -- -n
        for server in $NTPD_SERVERS; do
            set -- "$@" -p "$server"
        done
        start-stop-daemon -S -q -o -b -m -p "$PIDFILE" -x "$DAEMON" -- "$@"
        ;;
    stop)
        start-stop-daemon -K -q -o -p "$PIDFILE" -x "$DAEMON" || exit $?
        rm -f "$PIDFILE"
        ;;
    restart)
        "$0" stop && "$0" start
        ;;
    *)
        echo "Usage: $0 {start|stop|restart}" >&2
        exit 1
        ;;
esac
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-core/pynq-ntpd/files/pynq-ntpd.default" <<'PYNQ_MAINLINE_EOF'
NTPD_SERVERS="0.pool.ntp.org 1.pool.ntp.org 2.pool.ntp.org 3.pool.ntp.org"
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-core/pynq-ntpd/pynq-ntpd_1.0.bb" <<'PYNQ_MAINLINE_EOF'
SUMMARY = "NTP client startup for PYNQ-Z1"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"

SRC_URI = "file://pynq-ntpd \
           file://pynq-ntpd.default"

S = "${WORKDIR}"

inherit update-rc.d

INITSCRIPT_NAME = "pynq-ntpd"
INITSCRIPT_PARAMS = "start 60 2 3 4 5 . stop 20 0 1 6 ."

RDEPENDS:${PN} = "busybox"
CONFFILES:${PN} = "${sysconfdir}/default/pynq-ntpd"

do_install() {
    install -d ${D}${sysconfdir}/init.d ${D}${sysconfdir}/default
    install -m 0755 ${WORKDIR}/pynq-ntpd ${D}${sysconfdir}/init.d/pynq-ntpd
    install -m 0644 ${WORKDIR}/pynq-ntpd.default ${D}${sysconfdir}/default/pynq-ntpd
}
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-core/util-linux/files/0001-lsfd-parenthesize-bsearch-key.patch" <<'PYNQ_MAINLINE_EOF'
From: PYNQ-Z1 Yocto layer
Subject: [PATCH] lsfd: parenthesize compound literal in bsearch call

The trailing comma in the compound literal is interpreted as a macro
argument separator when the host libc defines bsearch as a macro. Group the
literal so that the call also compiles with glibc 2.43.

Upstream-Status: Pending

--- a/misc-utils/lsfd.c
+++ b/misc-utils/lsfd.c
@@ -1569,7 +1569,7 @@ static void mark_poll_fds_as_multiplexed(pid_t pid, struct proc *proc,
 		struct file *file = list_entry(f, struct file, files);
 		if (is_opened_file(file) && !file->multiplexed) {
 			int fd = file->association;
-			if (bsearch(&(struct pollfd){.fd = fd,}, local.iov_base,
+			if (bsearch(&((struct pollfd){.fd = fd,}), local.iov_base,
 				    nfds, sizeof(struct pollfd), pollfdcmp))
 				file->multiplexed = 1;
 		}
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-core/util-linux/util-linux_2.40.4.bbappend" <<'PYNQ_MAINLINE_EOF'
FILESEXTRAPATHS:prepend := "${THISDIR}/files:"

SRC_URI:append:class-native = "${@'' if 'pynqz1' in d.getVar('BBFILE_COLLECTIONS').split() else ' file://0001-lsfd-parenthesize-bsearch-key.patch'}"
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-devtools/bootgen/bootgen_2026.1.bbappend" <<'PYNQ_MAINLINE_EOF'
FILESEXTRAPATHS:prepend := "${THISDIR}/files:"

SRC_URI:append:class-native = "${@'' if 'pynqz1' in d.getVar('BBFILE_COLLECTIONS').split() else ' file://0001-cdo-load-cast-raw-data-to-char-pointer.patch'}"
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-devtools/bootgen/files/0001-cdo-load-cast-raw-data-to-char-pointer.patch" <<'PYNQ_MAINLINE_EOF'
From: PYNQ-Z1 Yocto layer
Subject: [PATCH] cdo-load: convert raw word buffer to byte pointer

The buffer loader uses a char pointer to read the decoded raw data. Convert
the uint32_t pointer explicitly so that the assignment compiles with GCC 15.

Upstream-Status: Pending

--- a/utils/src/cdo-load.c
+++ b/utils/src/cdo-load.c
@@ -137,7 +137,7 @@ CdoSequence * cdoseq_load_cdo_from_buffer(char * data, size_t size) {
     if (data == NULL) goto done;
     raw = cdoraw_decode(data, size);
     if (raw != NULL) {
-        data = raw->data;
+        data = (char *)raw->data;
         size = raw->size;
     }
     if (is_cdo_data(data, size)) {
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-kernel/linux/files/pynq-fpga.cfg" <<'PYNQ_MAINLINE_EOF'
CONFIG_FPGA=y
CONFIG_FPGA_MGR_ZYNQ_FPGA=y
CONFIG_FPGA_BRIDGE=y
CONFIG_FPGA_REGION=y
CONFIG_OF_FPGA_REGION=y
CONFIG_OF_OVERLAY=y
CONFIG_STRICT_DEVMEM=y
CONFIG_IO_STRICT_DEVMEM=y
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-kernel/linux/linux-pynq-mainline_7.3.7.bb" <<'PYNQ_MAINLINE_EOF'
SUMMARY = "Upstream stable Linux for PYNQ-Z1 experiments"
LICENSE = "GPL-2.0-only"
LIC_FILES_CHKSUM = "file://COPYING;md5=6bc538ed5bd9a7fc9398086aedcd7e46"

FILESEXTRAPATHS:prepend := "${THISDIR}/files:"
SRC_URI = "https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-${PV}.tar.xz \
    file://pynq-fpga.cfg"
SRC_URI[sha256sum] = "c4cbb90c12f90d59e49320b9ab0b5e7b7de0c15dd56ede5bc0c81ba16b30e59d"
LINUX_VERSION = "${PV}"
COMPATIBLE_MACHINE = "^pynq-z1$"

inherit kernel

S = "${WORKDIR}/linux-${PV}"
DEPENDS += "openssl-native util-linux-native pigz-native"
EXTRA_OEMAKE += 'KGZIP="pigz -p 1"'
KERNEL_IMAGETYPE = "zImage"
KERNEL_DEVICETREE = ""
KERNEL_CONFIG_COMMAND = "oe_runmake -C ${S} O=${B} multi_v7_defconfig"

do_configure:append() {
    ${S}/scripts/kconfig/merge_config.sh -m -O ${B} ${B}/.config ${WORKDIR}/pynq-fpga.cfg
    oe_runmake -C ${S} O=${B} olddefconfig
    grep -q '^CONFIG_FPGA_MGR_ZYNQ_FPGA=y' ${B}/.config || \
        bbfatal "CONFIG_FPGA_MGR_ZYNQ_FPGA was not enabled"
    grep -q '^CONFIG_OF_FPGA_REGION=y' ${B}/.config || \
        bbfatal "CONFIG_OF_FPGA_REGION was not enabled"
    grep -q '^CONFIG_IO_STRICT_DEVMEM=y' ${B}/.config || \
        bbfatal "CONFIG_IO_STRICT_DEVMEM was not enabled"
}
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-kernel/pynq-axi-led/files/Makefile" <<'PYNQ_MAINLINE_EOF'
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
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-kernel/pynq-axi-led/files/pynq_axi_led.c" <<'PYNQ_MAINLINE_EOF'
// SPDX-License-Identifier: GPL-2.0-only
/*
 * Platform driver for the PYNQ-Z1 OpenXC7 M_AXI_GP0 register peripheral.
 */

#include <linux/clk.h>
#include <linux/device.h>
#include <linux/interrupt.h>
#include <linux/io.h>
#include <linux/kernel.h>
#include <linux/leds.h>
#include <linux/mod_devicetable.h>
#include <linux/module.h>
#include <linux/platform_device.h>
#include <linux/spinlock.h>
#include <linux/sysfs.h>

#define PYNQ_AXI_REG_ID       0x00U
#define PYNQ_AXI_REG_CTRL     0x04U
#define PYNQ_AXI_REG_STATUS   0x08U
#define PYNQ_AXI_REG_COUNT    0x0CU
#define PYNQ_AXI_REG_SCRATCH  0x10U
#define PYNQ_AXI_REG_IRQ_EN   0x14U
#define PYNQ_AXI_REG_IRQ_STAT 0x18U
#define PYNQ_AXI_REG_IRQ_TRIG 0x1CU

#define PYNQ_AXI_ID_EXPECTED  0x50594E31U
#define PYNQ_AXI_NUM_LEDS     4
#define PYNQ_AXI_IRQ_ALL      0x7fU

struct pynq_axi_led_chan {
	struct led_classdev cdev;
	struct pynq_axi_led_priv *priv;
	unsigned int idx;
	char name[32];
};

struct pynq_axi_led_priv {
	struct device *dev;
	void __iomem *base;
	struct clk *clk;
	spinlock_t lock;
	int irq;
	u32 id_val;
	u64 irq_count;
	u32 last_irq_events;
	struct pynq_axi_led_chan leds[PYNQ_AXI_NUM_LEDS];
};

static void pynq_axi_led_brightness_set(struct led_classdev *led_cdev,
					enum led_brightness value)
{
	struct pynq_axi_led_chan *chan =
		container_of(led_cdev, struct pynq_axi_led_chan, cdev);
	struct pynq_axi_led_priv *priv = chan->priv;
	unsigned long flags;
	u32 bit = BIT(chan->idx);
	u32 ovr = BIT(chan->idx + 4);
	u32 ctrl;

	spin_lock_irqsave(&priv->lock, flags);
	ctrl = readl(priv->base + PYNQ_AXI_REG_CTRL);
	ctrl |= ovr;
	if (value != LED_OFF)
		ctrl |= bit;
	else
		ctrl &= ~bit;
	writel(ctrl, priv->base + PYNQ_AXI_REG_CTRL);
	spin_unlock_irqrestore(&priv->lock, flags);
}

static enum led_brightness
pynq_axi_led_brightness_get(struct led_classdev *led_cdev)
{
	struct pynq_axi_led_chan *chan =
		container_of(led_cdev, struct pynq_axi_led_chan, cdev);
	u32 st = readl(chan->priv->base + PYNQ_AXI_REG_STATUS);

	return (st & BIT(chan->idx)) ? LED_ON : LED_OFF;
}

static ssize_t device_id_show(struct device *dev, struct device_attribute *attr,
			      char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	u32 id = priv->id_val;

	return sysfs_emit(buf, "0x%08x (%c%c%c%c)\n", id,
			  (id >> 24) & 0xff, (id >> 16) & 0xff,
			  (id >> 8) & 0xff, id & 0xff);
}
static DEVICE_ATTR_RO(device_id);

static ssize_t fclk_hz_show(struct device *dev, struct device_attribute *attr,
			    char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);

	return sysfs_emit(buf, "%lu\n", clk_get_rate(priv->clk));
}
static DEVICE_ATTR_RO(fclk_hz);

static ssize_t cycle_count_show(struct device *dev,
				struct device_attribute *attr, char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);

	return sysfs_emit(buf, "%u\n", readl(priv->base + PYNQ_AXI_REG_COUNT));
}
static DEVICE_ATTR_RO(cycle_count);

static ssize_t led_state_show(struct device *dev, struct device_attribute *attr,
			      char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);

	return sysfs_emit(buf, "0x%x\n",
			  readl(priv->base + PYNQ_AXI_REG_STATUS) & 0xfU);
}
static DEVICE_ATTR_RO(led_state);

static ssize_t switches_show(struct device *dev, struct device_attribute *attr,
			     char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	u32 st = readl(priv->base + PYNQ_AXI_REG_STATUS);

	return sysfs_emit(buf, "0x%x\n", (st >> 4) & 0x3U);
}
static DEVICE_ATTR_RO(switches);

static ssize_t buttons_show(struct device *dev, struct device_attribute *attr,
			    char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	u32 st = readl(priv->base + PYNQ_AXI_REG_STATUS);

	return sysfs_emit(buf, "0x%x\n", (st >> 6) & 0xfU);
}
static DEVICE_ATTR_RO(buttons);

static ssize_t led_hw_mode_show(struct device *dev,
				struct device_attribute *attr, char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	u32 ctrl = readl(priv->base + PYNQ_AXI_REG_CTRL);

	return sysfs_emit(buf, "0x%x\n", (~(ctrl >> 4)) & 0xfU);
}

static ssize_t led_hw_mode_store(struct device *dev,
				 struct device_attribute *attr,
				 const char *buf, size_t count)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	unsigned long flags;
	u32 hw_mask, ctrl;
	int ret;

	ret = kstrtou32(buf, 0, &hw_mask);
	if (ret)
		return ret;
	if (hw_mask > 0xfU)
		return -EINVAL;

	spin_lock_irqsave(&priv->lock, flags);
	ctrl = readl(priv->base + PYNQ_AXI_REG_CTRL);
	ctrl &= ~0xf0U;
	ctrl |= ((~hw_mask) & 0xfU) << 4;
	writel(ctrl, priv->base + PYNQ_AXI_REG_CTRL);
	spin_unlock_irqrestore(&priv->lock, flags);

	return count;
}
static DEVICE_ATTR_RW(led_hw_mode);

static ssize_t scratch_show(struct device *dev, struct device_attribute *attr,
			    char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);

	return sysfs_emit(buf, "0x%08x\n",
			  readl(priv->base + PYNQ_AXI_REG_SCRATCH));
}

static ssize_t scratch_store(struct device *dev, struct device_attribute *attr,
			     const char *buf, size_t count)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	u32 val;
	int ret;

	ret = kstrtou32(buf, 0, &val);
	if (ret)
		return ret;
	writel(val, priv->base + PYNQ_AXI_REG_SCRATCH);
	return count;
}
static DEVICE_ATTR_RW(scratch);

static ssize_t irq_count_show(struct device *dev, struct device_attribute *attr,
			      char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	unsigned long flags;
	u64 cnt;

	spin_lock_irqsave(&priv->lock, flags);
	cnt = priv->irq_count;
	spin_unlock_irqrestore(&priv->lock, flags);

	return sysfs_emit(buf, "%llu\n", cnt);
}
static DEVICE_ATTR_RO(irq_count);

static ssize_t irq_last_events_show(struct device *dev,
				    struct device_attribute *attr, char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	unsigned long flags;
	u32 ev;

	spin_lock_irqsave(&priv->lock, flags);
	ev = priv->last_irq_events;
	spin_unlock_irqrestore(&priv->lock, flags);

	return sysfs_emit(buf, "0x%02x\n", ev);
}
static DEVICE_ATTR_RO(irq_last_events);

static ssize_t irq_enable_show(struct device *dev,
			       struct device_attribute *attr, char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);

	return sysfs_emit(buf, "0x%02x\n",
			  readl(priv->base + PYNQ_AXI_REG_IRQ_EN) & PYNQ_AXI_IRQ_ALL);
}

static ssize_t irq_enable_store(struct device *dev,
				struct device_attribute *attr,
				const char *buf, size_t count)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	unsigned long flags;
	u32 val;
	int ret;

	ret = kstrtou32(buf, 0, &val);
	if (ret)
		return ret;
	if (val > PYNQ_AXI_IRQ_ALL)
		return -EINVAL;

	spin_lock_irqsave(&priv->lock, flags);
	writel(val, priv->base + PYNQ_AXI_REG_IRQ_EN);
	spin_unlock_irqrestore(&priv->lock, flags);
	return count;
}
static DEVICE_ATTR_RW(irq_enable);

static ssize_t irq_trigger_store(struct device *dev,
				 struct device_attribute *attr,
				 const char *buf, size_t count)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	unsigned long flags;
	u32 val;
	int ret;

	ret = kstrtou32(buf, 0, &val);
	if (ret)
		return ret;
	if (val == 0 || val > PYNQ_AXI_IRQ_ALL)
		return -EINVAL;

	spin_lock_irqsave(&priv->lock, flags);
	writel(val, priv->base + PYNQ_AXI_REG_IRQ_TRIG);
	spin_unlock_irqrestore(&priv->lock, flags);
	return count;
}
static DEVICE_ATTR_WO(irq_trigger);

static struct attribute *pynq_axi_led_attrs[] = {
	&dev_attr_device_id.attr,
	&dev_attr_fclk_hz.attr,
	&dev_attr_cycle_count.attr,
	&dev_attr_led_state.attr,
	&dev_attr_switches.attr,
	&dev_attr_buttons.attr,
	&dev_attr_led_hw_mode.attr,
	&dev_attr_scratch.attr,
	&dev_attr_irq_count.attr,
	&dev_attr_irq_last_events.attr,
	&dev_attr_irq_enable.attr,
	&dev_attr_irq_trigger.attr,
	NULL,
};
ATTRIBUTE_GROUPS(pynq_axi_led);

static irqreturn_t pynq_axi_led_isr_hard(int irq, void *data)
{
	struct pynq_axi_led_priv *priv = data;
	u32 enabled, pending;

	spin_lock(&priv->lock);
	enabled = readl(priv->base + PYNQ_AXI_REG_IRQ_EN) & PYNQ_AXI_IRQ_ALL;
	pending = readl(priv->base + PYNQ_AXI_REG_IRQ_STAT) & enabled;
	if (!pending) {
		spin_unlock(&priv->lock);
		return IRQ_NONE;
	}
	writel(pending, priv->base + PYNQ_AXI_REG_IRQ_STAT);
	/* Readback flushes posted M_AXI_GP0 write so IRQF2P[0] drops before GIC EOI */
	(void)readl(priv->base + PYNQ_AXI_REG_IRQ_STAT);
	priv->irq_count++;
	priv->last_irq_events = pending;
	spin_unlock(&priv->lock);

	return IRQ_WAKE_THREAD;
}

static irqreturn_t pynq_axi_led_isr_thread(int irq, void *data)
{
	struct pynq_axi_led_priv *priv = data;

	sysfs_notify(&priv->dev->kobj, NULL, "irq_count");
	return IRQ_HANDLED;
}

static void pynq_axi_led_disable_irq_hw(void *data)
{
	struct pynq_axi_led_priv *priv = data;

	writel(0, priv->base + PYNQ_AXI_REG_IRQ_EN);
	writel(PYNQ_AXI_IRQ_ALL, priv->base + PYNQ_AXI_REG_IRQ_STAT);
	(void)readl(priv->base + PYNQ_AXI_REG_IRQ_EN);
}

static void pynq_axi_led_reset_ctrl(void *data)
{
	struct pynq_axi_led_priv *priv = data;

	writel(0, priv->base + PYNQ_AXI_REG_CTRL);
}

static int pynq_axi_led_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct pynq_axi_led_priv *priv;
	unsigned int i;
	int ret;

	priv = devm_kzalloc(dev, sizeof(*priv), GFP_KERNEL);
	if (!priv)
		return -ENOMEM;

	priv->dev = dev;
	spin_lock_init(&priv->lock);

	priv->clk = devm_clk_get_enabled(dev, "s_axi_aclk");
	if (IS_ERR(priv->clk))
		return dev_err_probe(dev, PTR_ERR(priv->clk),
				     "failed to enable s_axi_aclk\n");

	priv->base = devm_platform_ioremap_resource(pdev, 0);
	if (IS_ERR(priv->base))
		return PTR_ERR(priv->base);

	priv->id_val = readl(priv->base + PYNQ_AXI_REG_ID);
	if (priv->id_val != PYNQ_AXI_ID_EXPECTED) {
		dev_err(dev, "unexpected peripheral ID 0x%08x (expected 0x%08x)\n",
			priv->id_val, PYNQ_AXI_ID_EXPECTED);
		return -ENODEV;
	}

	platform_set_drvdata(pdev, priv);

	ret = devm_add_action_or_reset(dev, pynq_axi_led_reset_ctrl, priv);
	if (ret)
		return ret;

	priv->irq = platform_get_irq_optional(pdev, 0);
	if (priv->irq == -EPROBE_DEFER)
		return -EPROBE_DEFER;
	if (priv->irq > 0) {
		writel(0, priv->base + PYNQ_AXI_REG_IRQ_EN);
		writel(PYNQ_AXI_IRQ_ALL, priv->base + PYNQ_AXI_REG_IRQ_STAT);
		(void)readl(priv->base + PYNQ_AXI_REG_IRQ_STAT);

		ret = devm_request_threaded_irq(dev, priv->irq,
						pynq_axi_led_isr_hard,
						pynq_axi_led_isr_thread,
						IRQF_ONESHOT,
						dev_name(dev), priv);
		if (ret)
			return dev_err_probe(dev, ret,
					     "failed to request IRQ %d\n",
					     priv->irq);

		writel(PYNQ_AXI_IRQ_ALL, priv->base + PYNQ_AXI_REG_IRQ_EN);
		ret = devm_add_action_or_reset(dev, pynq_axi_led_disable_irq_hw,
					       priv);
		if (ret)
			return ret;
	}

	for (i = 0; i < PYNQ_AXI_NUM_LEDS; i++) {
		struct pynq_axi_led_chan *chan = &priv->leds[i];

		chan->priv = priv;
		chan->idx = i;
		snprintf(chan->name, sizeof(chan->name), "pynq-z1:green:ld%u", i);
		chan->cdev.name = chan->name;
		chan->cdev.max_brightness = LED_ON;
		chan->cdev.brightness_set = pynq_axi_led_brightness_set;
		chan->cdev.brightness_get = pynq_axi_led_brightness_get;

		ret = devm_led_classdev_register(dev, &chan->cdev);
		if (ret)
			return dev_err_probe(dev, ret,
					     "failed to register %s\n",
					     chan->name);
	}

	dev_info(dev, "probed OpenXC7 M_AXI_GP0 peripheral ('PYN1', FCLK0=%lu Hz, irq=%d)\n",
		 clk_get_rate(priv->clk), priv->irq);
	return 0;
}

static const struct of_device_id pynq_axi_led_of_match[] = {
	{ .compatible = "openxc7,pynq-z1-axi-led-1.0" },
	{ }
};
MODULE_DEVICE_TABLE(of, pynq_axi_led_of_match);

static struct platform_driver pynq_axi_led_driver = {
	.probe = pynq_axi_led_probe,
	.driver = {
		.name = "pynq-axi-led",
		.of_match_table = pynq_axi_led_of_match,
		.dev_groups = pynq_axi_led_groups,
	},
};
module_platform_driver(pynq_axi_led_driver);

MODULE_DESCRIPTION("PYNQ-Z1 OpenXC7 M_AXI_GP0 LED and status peripheral driver");
MODULE_LICENSE("GPL");
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-kernel/pynq-axi-led/files/pynq_fpga_ovl.c" <<'PYNQ_MAINLINE_EOF'
// SPDX-License-Identifier: GPL-2.0-only
/*
 * Runtime Device Tree Overlay loader for Zynq-7000 of-fpga-region.
 *
 * Loading this module applies /lib/firmware/<dtbo> (default:
 * pynq-z1-axi-led.dtbo), causing of-fpga-region and zynq-fpga to program the
 * OpenXC7 bitstream over PCAP DMA, open PL<->PS level shifters, and populate
 * child AXI platform devices. Unloading removes the overlay cleanly.
 */

#include <linux/firmware.h>
#include <linux/init.h>
#include <linux/kernel.h>
#include <linux/module.h>
#include <linux/of.h>

static char *dtbo = "pynq-z1-axi-led.dtbo";
module_param(dtbo, charp, 0444);
MODULE_PARM_DESC(dtbo, "DT overlay firmware filename under /lib/firmware");

static int ovcs_id;

static int __init pynq_fpga_ovl_init(void)
{
	const struct firmware *fw;
	struct device_node *existing;
	int ret;

	existing = of_find_node_by_path("/fpga-region/axi-led-ctrl@40000000");
	if (existing) {
		of_node_put(existing);
		pr_err("pynq_fpga_ovl: /fpga-region/axi-led-ctrl@40000000 already present\n");
		return -EEXIST;
	}

	ret = request_firmware(&fw, dtbo, NULL);
	if (ret) {
		pr_err("pynq_fpga_ovl: request_firmware(%s) failed: %d\n",
		       dtbo, ret);
		return ret;
	}

	ovcs_id = 0;
	ret = of_overlay_fdt_apply(fw->data, fw->size, &ovcs_id, NULL);
	release_firmware(fw);

	if (ret) {
		pr_err("pynq_fpga_ovl: of_overlay_fdt_apply(%s) failed: %d\n",
		       dtbo, ret);
		if (ovcs_id > 0) {
			of_overlay_remove(&ovcs_id);
			ovcs_id = 0;
		}
		return ret;
	}

	pr_info("pynq_fpga_ovl: applied overlay %s (changeset %d)\n",
		dtbo, ovcs_id);
	return 0;
}

static void __exit pynq_fpga_ovl_exit(void)
{
	if (ovcs_id > 0) {
		int ret = of_overlay_remove(&ovcs_id);

		if (ret)
			pr_err("pynq_fpga_ovl: of_overlay_remove failed: %d\n",
			       ret);
		else
			pr_info("pynq_fpga_ovl: removed overlay changeset\n");
		ovcs_id = 0;
	}
}

module_init(pynq_fpga_ovl_init);
module_exit(pynq_fpga_ovl_exit);

MODULE_DESCRIPTION("Runtime DT overlay loader for PYNQ-Z1 OpenXC7 of-fpga-region");
MODULE_LICENSE("GPL");
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-kernel/pynq-axi-led/pynq-axi-led_1.0.bb" <<'PYNQ_MAINLINE_EOF'
SUMMARY = "Kernel driver and runtime DT overlay loader for PYNQ-Z1 OpenXC7 M_AXI_GP0"
LICENSE = "GPL-2.0-only"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/GPL-2.0-only;md5=801f80980d171dd6425610833a22dbe6"
COMPATIBLE_MACHINE = "^pynq-z1$"

inherit module

SRC_URI = "file://Makefile \
    file://pynq_axi_led.c \
    file://pynq_fpga_ovl.c"

S = "${WORKDIR}"

RPROVIDES:${PN} += "kernel-module-pynq-axi-led kernel-module-pynq-fpga-ovl"
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-support/chrony/chrony_%.bbappend" <<'PYNQ_MAINLINE_EOF'
FILESEXTRAPATHS:prepend := "${THISDIR}/files:"

SRC_URI:append = " file://pynq-chrony.conf"
PACKAGECONFIG:remove = "editline"

do_install:append() {
    install -m 0644 ${WORKDIR}/pynq-chrony.conf ${D}${sysconfdir}/chrony.conf
}
PYNQ_MAINLINE_EOF
  cat > "$LAYER/recipes-support/chrony/files/pynq-chrony.conf" <<'PYNQ_MAINLINE_EOF'
server 0.pool.ntp.org iburst
server 1.pool.ntp.org iburst
server 2.pool.ntp.org iburst
server 3.pool.ntp.org iburst

makestep 1.0 3
driftfile /var/lib/chrony/drift
rtcsync
cmdport 0
PYNQ_MAINLINE_EOF
  cat > "$LAYER/scripts/stage-boot.sh" <<'PYNQ_MAINLINE_EOF'
#!/bin/sh
set -eu

if [ "$#" -ne 2 ]; then
    echo "Usage: $0 PUBLIC_BOOT_DIR DEPLOY_DIR_IMAGE" >&2
    exit 2
fi

boot_dir=$(cd "$1" && pwd)
deploy_dir=$(cd "$2" && pwd)
test -r "$deploy_dir/zImage"

(
    cd "$boot_dir"
    sha256sum -c <<'EOF'
b1c6a83331f60e1be6da1bc37cad023a1a7f7fe033c632a59dc73829b99325c8  BOOT.BIN
3b9b939dfab95e26e69855ab23fc84e6e2ab9431ab71998aece3db7f2a8c37cd  boot.scr
b4e9acf9b05066a8a215b05100fe87cd5c24433d64a6c97f4e4a4da0895263ea  image.ub
EOF
)

mkdir "$deploy_dir/pynq-mainline"
cd "$deploy_dir/pynq-mainline"
install -m 0644 "$boot_dir/BOOT.BIN" BOOT.BIN
install -m 0644 "$boot_dir/boot.scr" boot.scr
dumpimage -T flat_dt -p 1 -o system.dtb "$boot_dir/image.ub"
cp "$deploy_dir/zImage" zImage

cat > image.its <<'EOF'
/dts-v1/;
/ {
    description = "Experimental PYNQ-Z1 mainline kernel";
    #address-cells = <1>;
    images {
        kernel-0 {
            description = "Linux 7.3.7";
            data = /incbin/("zImage");
            type = "kernel";
            arch = "arm";
            os = "linux";
            compression = "none";
            load = <0x00080000>;
            entry = <0x00080000>;
            hash-0 { algo = "sha1"; };
        };
        fdt-0 {
            description = "PYNQ v3.1.1 device tree";
            data = /incbin/("system.dtb");
            type = "flat_dt";
            arch = "arm";
            compression = "none";
            hash-0 { algo = "sha1"; };
        };
    };
    configurations {
        default = "conf-1";
        conf-1 {
            kernel = "kernel-0";
            fdt = "fdt-0";
        };
    };
};
EOF
mkimage -f image.its image.ub
dumpimage -l image.ub
PYNQ_MAINLINE_EOF
  cat > "$LAYER/wic/pynq-z1-ab-sd.wks" <<'PYNQ_MAINLINE_EOF'
# A/B dual-rootfs + persistent data SD card layout for PYNQ-Z1 Verified Boot
part /boot --source bootimg-partition --ondisk mmcblk0 --fstype=vfat --mkfs-extraopts="-S 512 -F 32 --invariant" --label boot --active --align 4 --size 128
part / --source rootfs --ondisk mmcblk0 --fstype=ext4 --label rootfs_a --fsuuid 6f5c9c10-7b21-4e3a-9d01-50594e51000a --align 4
part --source rootfs --ondisk mmcblk0 --fstype=ext4 --label rootfs_b --fsuuid 6f5c9c10-7b21-4e3a-9d01-50594e51000b --align 4
part --ondisk mmcblk0 --fstype=ext4 --label data --fsuuid 6f5c9c10-7b21-4e3a-9d01-50594e51000d --align 4 --size 32

bootloader --ptable msdos
PYNQ_MAINLINE_EOF
  cat > "$LAYER/wic/pynq-z1-sd.wks" <<'PYNQ_MAINLINE_EOF'
# Single-slot SD card layout for PYNQ-Z1 with deterministic filesystem UUIDs and FAT timestamps
part /boot --source bootimg-partition --ondisk mmcblk0 --fstype=vfat --mkfs-extraopts="-S 512 -F 32 --invariant" --label boot --active --align 4 --size 128
part / --source rootfs --ondisk mmcblk0 --fstype=ext4 --label rootfs --fsuuid 6f5c9c10-7b21-4e3a-9d01-50594e510002 --align 4

bootloader --ptable msdos
PYNQ_MAINLINE_EOF
  chmod +x "$LAYER/recipes-bsp/u-boot/files/gen_ps7_init_pynq_z1.py"
)
````
