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

Розмістіть шар `meta-pynq-z1-mainline` у `$HOME/yocto/meta-pynq-z1-mainline`,
склонувавши репозиторій проєкту:

```bash
git clone https://github.com/nick-fedchik/Yocto-Linux-PYNQ-Z1.git "$HOME/yocto/repo" &&
ln -s "$HOME/yocto/repo/meta-pynq-z1-mainline" "$HOME/yocto/meta-pynq-z1-mainline"
```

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

## Вихідні коди шару `meta-pynq-z1-mainline`

Усі рецепти BitBake, генератор `gen_ps7_init_pynq_z1.py`, код Verilog RTL із
тестбенчем `iverilog`, накладення Device Tree, драйвер ядра `pynq-axi-led`,
утиліта `pynq-ab-update` та шаблони `TEMPLATECONF` опубліковані у репозиторії
[nick-fedchik/Yocto-Linux-PYNQ-Z1](https://github.com/nick-fedchik/Yocto-Linux-PYNQ-Z1)
(каталог `meta-pynq-z1-mainline/`, 68 файлів; повний однофайловий варіант із
Додатком А також збережено в `docs/PYNQ-Z1-Yocto-Linux-Mainline-Guideline-UA.md`).
