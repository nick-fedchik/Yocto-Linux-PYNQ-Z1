# PYNQ-Z1: базова система на Yocto

Покрокове керівництво для системного інженера

**Стан на 5 грудня 2026 року:** образ зібрано та перевірено на хості.
Завантаження й роботу на платі ще не перевірено.

## 1. Мета та межі

Мета першого етапу — отримати мінімальну кореневу файлову систему Yocto для
Digilent PYNQ-Z1 та SD-образ, який використовує наявний ланцюг завантаження
PYNQ. Плата має Zynq-7020 з двома ядрами Cortex-A9.

Запланований ланцюг завантаження:

1. Zynq завантажує наявний `BOOT.BIN`.
2. U-Boot знаходить `boot.scr` на першому розділі.
3. Скрипт завантажує `image.ub`: FIT з ядром Linux 6.6.10 та device tree.
4. Ядро монтує Yocto rootfs з `/dev/mmcblk0p2`.

```mermaid
sequenceDiagram
    autonumber
    participant SD as Картка MicroSD (2 розділи MBR)
    participant ROM as BootROM і готовий BOOT.BIN
    participant UB as U-Boot і готовий boot.scr
    participant KRN as Готовий FIT image.ub (Linux 6.6.10)
    participant RFS as Розділ Yocto ext4 (/dev/mmcblk0p2)

    ROM->>SD: Читання готового BOOT.BIN із розділу FAT32
    ROM->>UB: Ініціалізація пам'яті та запуск U-Boot
    UB->>SD: Читання boot.scr та контейнера image.ub
    UB->>KRN: Передача керування ядру Linux 6.6.10 і DTB
    KRN->>RFS: Монтування зібраної в Yocto кореневої ФС
    Note over RFS: BusyBox, glibc, SysV init,<br/>DHCP-клієнт та SSH-сервер Dropbear
```

Пункти 1–4 описують запланований шлях; його ще треба підтвердити на платі.
У rootfs є BusyBox, glibc, SysV init, DHCP-клієнт і Dropbear для SSH.
Окремо в rootfs присутнє зібране Yocto ядро 6.18, але цей boot-ланцюг його
не використовує.

**Це не повний образ PYNQ.** Python-бібліотеки PYNQ, базовий PL overlay та
інструменти OpenXC7 до цього образу не інтегровані. XSA і Vivado не потрібні
для описаної збірки, оскільки boot-файли беруться готовими; це не означає,
що їхній початковий ланцюг створено відкритими інструментами.

**Безпека:** поточний локальний образ зібрано з `debug-tweaks`, порожнім
паролем `root` і SSH-сервером. Його можна використовувати лише на
ізольованому стенді. Перед підключенням до незахищеної мережі приберіть
`debug-tweaks`, налаштуйте автентифікацію та перевірте її на новому образі.
Не поширюйте резервні копії без перевірки на облікові дані.

## 2. Склад робочої теки

Приклади нижче припускають таке розташування:

```text
~/yocto/
├── meta-pynq-z1/                 власний шар
├── sources/
│   ├── poky/
│   ├── meta-arm/
│   └── meta-xilinx/
├── pynq-public/                  завантажений образ і boot-файли
└── build/                        конфігурація та результати
```

### 2.1. Джерело boot-файлів

У розділі 5 ці три файли отримуються з публічно доступного
[образу PYNQ-Z1 v3.1.1](https://www.pynq.io/boards.html). Їх побітово
порівняно з файлами, використаними в наявній збірці:

| Файл | Призначення в цій роботі |
|---|---|
| `BOOT.BIN` | Готовий образ завантаження Zynq з ланцюгом завантаження. |
| `boot.scr` | Скрипт U-Boot, який завантажує `image.ub`. |
| `image.ub` | FIT з ядром Linux 6.6.10 і device tree для плати. |

Це публічно доступні **готові двійкові файли**, а не підтвердження відкритої
відтворюваної збірки обладнання чи boot-прошивки через OpenXC7. Їхню сумісність
із цим rootfs на платі ще не перевірено. Копіюються тільки три зазначені файли,
не решта системи PYNQ.

Шар містить конфігурації machine і distro, рецепт образу, WIC-розмітку та
два локальні виправлення `util-linux-native` і `bootgen-native` для
сумісності з інструментами хоста.

## 3. Підготовка хоста

Для відтворення на новій машині доцільно використовувати виділену VM з Ubuntu
22.04 або 24.04: вони є в переліку перевірених хостів цієї редакції
Scarthgap. Ubuntu 26.04.1 використовувалася для поточної збірки, але не є
перевіреним хостом цієї редакції; можливі додаткові помилки сумісності.

Потрібні інтернет-доступ, достатній запас диска для джерел, кешу та збірки
і доступні user namespaces. Для початкової збірки практично виділити не
менше 100 ГіБ вільного місця та контролювати пам'ять. Команди збірки
запускайте звичайним користувачем, **не через `sudo`**.

На Ubuntu встановіть пакети, зазначені документацією цієї версії Yocto:

```bash
sudo apt update
sudo apt install build-essential chrpath cpio debianutils diffstat file gawk \
  fdisk gcc git iputils-ping libacl1 liblz4-tool locales mtools python3 python3-git \
  python3-jinja2 python3-pexpect python3-pip python3-subunit socat texinfo \
  unzip wget xz-utils zstd
sudo locale-gen en_US.UTF-8
locale -a | grep -i 'en_US.*utf'
df -h "$HOME"
free -h
```

### 3.1. User namespaces

У VM або на хості, де це дозволено політикою, перевірте:

```bash
unshare --user --map-root-user true
```

Успішне завершення без повідомлень — попередня перевірка. Якщо команда
завершується помилкою `uid_map: Operation not permitted`, перевірте AppArmor
та, якщо застосовно, обмеження контейнера. На поточному Ubuntu 26.04 журнал
AppArmor підтвердив відмову `unprivileged_userns`.

Не вимикайте глобальне `kernel.apparmor_restrict_unprivileged_userns` на
спільному хості без рішення адміністратора. Для поточного хоста адміністратор
замість цього встановив окрему копію Python 3.12 та AppArmor-профіль з
дозволом `userns`. Профіль має `flags=(unconfined)`: він **не ізолює Python**
і дозволяє довільному коду, який запускається через цю копію, створювати
user namespaces. Доступ до виконуваного файлу мають члени визначеної групи.
Це компроміс безпеки, а не дозвіл виключно для BitBake.

Наведений нижче профіль застосовано на Ubuntu 26.04. Для Ubuntu 22.04 цей
варіант не потрібний; для інших версій не припускайте сумісності профілю без
перевірки. На **новому** хості налаштовуйте його лише з дозволу
адміністратора. Переконайтеся, що `/usr/bin/python3.12` існує, а каталог
`/usr/local/libexec/yocto` і файл `/etc/apparmor.d/yocto-bitbake-python` ще
не існують; не перезаписуйте наявні файли:

```bash
test -x /usr/bin/python3.12 &&
test ! -e /usr/local/libexec/yocto &&
test ! -L /usr/local/libexec/yocto &&
test ! -e /usr/local/libexec/yocto/python3 &&
test ! -L /usr/local/libexec/yocto/python3 &&
test ! -e /etc/apparmor.d/yocto-bitbake-python &&
test ! -L /etc/apparmor.d/yocto-bitbake-python &&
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

Python 3.12 не обов'язково встановлений за замовчуванням у Ubuntu 26.04.
Якщо `/usr/bin/python3.12` немає або профіль не завантажується, узгодьте
встановлення та підтримку відповідної версії Python з адміністратором чи
використайте VM; не обходьте обмеження неперевіреною зміною системної
політики.

На вже налаштованому хості перед кожною збіркою:

```bash
export PATH="/usr/local/libexec/yocto:$PATH"
command -v python3
python3 -c 'print(open("/proc/self/attr/current").read().strip())'
```

Очікуються `/usr/local/libexec/yocto/python3` та профіль
`yocto-bitbake-python (unconfined)`. Звичайний `unshare` при цьому все ще
може бути заблокований: дозвіл прив'язаний до окремого Python. Після
оновлення системного Python 3.12 адміністратор має оновити його копію,
зберігши власника, групу й режим доступу.

Після отримання джерел у розділі 4 механізм BitBake можна перевірити з кореня
`~/yocto`:

```bash
PYTHONPATH="$PWD/sources/poky/bitbake/lib" python3 -c '
import os, bb.utils
before = os.readlink("/proc/self/ns/net")
bb.utils.disable_network()
assert os.readlink("/proc/self/ns/net") != before, "network namespace not created"
print("BitBake network namespace created")
'
```

Ця перевірка стосується вибраного `python3`; перед нею встановіть `PATH`, як
описано вище, або використовуйте відповідно налаштовану VM.

## 4. Джерела та конфігурація

Використовується Yocto Project **Scarthgap**, BitBake 2.8.1. Поточна збірка
використовувала такі ревізії:

| Джерело | Коміт |
|---|---|
| Poky | `0096c7084e2bcfb9f136e827a7fe94920744ac6a` |
| meta-arm | `0a4b911d9fd63ab29c4532a907fae3282dbdcfe4` |
| meta-xilinx | `79fd6ec8b1d373c9b8aa988d51558c250fc81ad3` |

Спочатку створіть `meta-pynq-z1` за повними командами додатка А. Потім у
**новій порожній** робочій теці отримайте публічні джерела. Не виконуйте ці
команди поверх наявних каталогів або незбережених змін:

```bash
cd "$HOME/yocto"
mkdir sources
git clone --branch scarthgap https://git.yoctoproject.org/poky sources/poky
git clone --branch scarthgap https://git.yoctoproject.org/meta-arm sources/meta-arm
git clone --branch scarthgap https://github.com/Xilinx/meta-xilinx.git sources/meta-xilinx
git -C sources/poky checkout --detach 0096c7084e2bcfb9f136e827a7fe94920744ac6a
git -C sources/meta-arm checkout --detach 0a4b911d9fd63ab29c4532a907fae3282dbdcfe4
git -C sources/meta-xilinx checkout --detach 79fd6ec8b1d373c9b8aa988d51558c250fc81ad3
```

Зафіксовані коміти дають той самий стан зовнішніх шарів, але самі по собі не
гарантують побітово ідентичний результат. Для наявного дерева перевіряйте
ревізії через `git -C sources/<шар> rev-parse HEAD`, не перезаписуючи локальні
зміни. Версію власного шару `meta-pynq-z1`, build-конфігурацію та походження
boot-файлів також потрібно зберегти окремо.

Ініціалізуйте build directory:

```bash
cd "$HOME/yocto"
TEMPLATECONF="$PWD/meta-pynq-z1/conf/templates/default" \
  source sources/poky/oe-init-build-env build
bitbake-layers show-layers
```

Команда `source` переводить поточну оболонку в `build/`. Для нового
`build/conf/` шаблон задає `MACHINE = "pynq-z1"` і `DISTRO = "pynq-z1"`.
Якщо `build/conf/` уже існує, перевірте ці значення вручну: ініціалізація не
замінює наявну конфігурацію. У списку шарів має бути `pynqz1`.

За потреби обмежте паралельність у `build/conf/local.conf`, наприклад:

```bitbake
BB_NUMBER_THREADS = "4"
PARALLEL_MAKE = "-j 4"
```

Перше значення — кількість одночасних завдань BitBake, друге — паралельність
окремого `make`; це не спільна межа в чотири процеси. Підбирайте значення за
наявною RAM і навантаженням хоста.

## 5. Збірка rootfs та SD-образу

Цей приклад призначений для **ізольованого стенда**. Щоб виконати вхід із
розділу 8, додайте до `build/conf/local.conf` перед першою збіркою:

```bitbake
EXTRA_IMAGE_FEATURES += "debug-tweaks"
```

Це дозволяє небезпечний вхід без пароля; не підключайте такий образ до
незахищеної мережі. Для іншого середовища замість цього налаштуйте й
перевірте автентифікацію перед збіркою; це окреме завдання.

З поточної оболонки `build/` можна спочатку зібрати rootfs. Якщо використано
профіль Ubuntu 26.04 з розділу 3.1, спочатку встановіть описаний там `PATH`
у цій оболонці:

```bash
bitbake pynq-z1-image
```

Стандартні результати — `ext4` і `tar.gz` у
`build/tmp/deploy/images/pynq-z1/` відносно `~/yocto`. Завантажте офіційний
архів і отримайте файли з його першого FAT-розділу без монтування та прав root.
Архів займає приблизно 1,8 ГіБ, розпакований образ — 7,8 ГіБ; додатково
потрібно щонайменше 10 ГіБ вільного місця. Команди створюють нову теку і не
перезаписують наявну. Якщо якась команда завершилася помилкою, зупиніться,
з'ясуйте причину та використайте нову порожню теку або видаліть лише
незавершену теку після перевірки її вмісту.

```bash
cd "$HOME/yocto"
(
  set -eu
  mkdir pynq-public
  cd pynq-public
  wget -O pynq_z1_v3.1.1.zip https://download.amd.com/opendownload/pynq/pynq_z1_v3.1.1.zip
  unzip -t pynq_z1_v3.1.1.zip
  unzip -n pynq_z1_v3.1.1.zip
  IMG="$PWD/pynq_z1_v3.1.1.img"
  test -f "$IMG"
  OFFSET=$(sfdisk --json "$IMG" | python3 -c '
import json, sys
t = json.load(sys.stdin)["partitiontable"]
p = t["partitions"][0]
if t["label"] != "dos" or p["type"].lower() not in ("b", "c"):
    raise SystemExit("Expected an MBR FAT32 first partition")
print(p["start"] * t["sectorsize"])
')
  mkdir boot
  for f in BOOT.BIN boot.scr image.ub; do
    mcopy -i "$IMG@@$OFFSET" "::/$f" "boot/$f"
  done
  cd boot
  sha256sum -c <<'EOF'
b1c6a83331f60e1be6da1bc37cad023a1a7f7fe033c632a59dc73829b99325c8  BOOT.BIN
3b9b939dfab95e26e69855ab23fc84e6e2ab9431ab71998aece3db7f2a8c37cd  boot.scr
b4e9acf9b05066a8a215b05100fe87cd5c24433d64a6c97f4e4a4da0895263ea  image.ub
EOF
)
```

Якщо будь-який крок або перевірка суми завершилися помилкою, зупиніться.
Суми визначають конкретні файли для цієї збірки, але не засвідчують
автентичність завантаження. Для іншого випуску окремо перевірте ядро,
device tree і boot-скрипт. Після успішного отримання скопіюйте **лише** три
boot-файли:

```bash
cd "$HOME/yocto"
BOOT_SRC="$HOME/yocto/pynq-public/boot"
test -r "$BOOT_SRC/BOOT.BIN" && test -r "$BOOT_SRC/boot.scr" &&
test -r "$BOOT_SRC/image.ub" &&
install -Dm0644 "$BOOT_SRC/BOOT.BIN" \
  build/tmp/deploy/images/pynq-z1/pynq-original/BOOT.BIN &&
install -Dm0644 "$BOOT_SRC/boot.scr" \
  build/tmp/deploy/images/pynq-z1/pynq-original/boot.scr &&
install -Dm0644 "$BOOT_SRC/image.ub" \
  build/tmp/deploy/images/pynq-z1/pynq-original/image.ub &&
sha256sum build/tmp/deploy/images/pynq-z1/pynq-original/{BOOT.BIN,boot.scr,image.ub}
```

Якщо файли вже є, `install` їх перезапише: перед повторним копіюванням
переконайтеся, що це потрібна версія. Скопійовані файли повинні мати такі
контрольні суми SHA-256:

```text
b1c6a83331f60e1be6da1bc37cad023a1a7f7fe033c632a59dc73829b99325c8  BOOT.BIN
3b9b939dfab95e26e69855ab23fc84e6e2ab9431ab71998aece3db7f2a8c37cd  boot.scr
b4e9acf9b05066a8a215b05100fe87cd5c24433d64a6c97f4e4a4da0895263ea  image.ub
```

Інша перевірена пара boot-файлів може мати інші суми; перед її застосуванням
потрібно перевірити сумісність ядра, device tree та rootfs.

Додайте до `build/conf/local.conf`, якщо цього рядка ще немає:

```bitbake
IMAGE_FSTYPES:append:pn-pynq-z1-image = " wic"
```

Поверніться до середовища збірки й створіть образ:

```bash
cd "$HOME/yocto"
source sources/poky/oe-init-build-env build
bitbake pynq-z1-image
ls -lhL tmp/deploy/images/pynq-z1/pynq-z1-image-pynq-z1.rootfs.{wic,ext4,tar.gz}
sha256sum tmp/deploy/images/pynq-z1/pynq-z1-image-pynq-z1.rootfs.wic
```

Якщо використовується профіль Ubuntu 26.04 із розділу 3.1, його `PATH` має
бути заданий у цій оболонці до запуску BitBake. Якщо очищено каталог розгортання
(`tmp/deploy`) або змінилися оригінальні boot-файли, скопіюйте їх повторно. BitBake
відстежує вміст **скопійованих**, а не вихідних файлів.

## 6. Що містить WIC

Поточний `pynq-z1-image-pynq-z1.rootfs.wic` має логічний розмір приблизно
271 МіБ і MBR з двома розділами:

| Розділ | Вміст | Приблизний розмір |
|---|---|---:|
| 1, FAT32, активний | `BOOT.BIN`, `boot.scr`, `image.ub` | 166 МіБ |
| 2, ext4 | коренева файлова система Yocto | 104 МіБ |

Файли завантаження займають близько 8 МіБ; у ext4 зайнято близько 22 МіБ
разом із метаданими. Решта — запас. WIC за замовчуванням застосовує
коефіцієнт 1,3 до розмірів розділів. Файл на хості може бути розрідженим і
фізично займати менше місця, але на SD розділи матимуть повний розмір.

```mermaid
pie showData
    title Розподіл обсягу образу WIC (~270 МіБ на носії)
    "Файли старту у FAT32 (МіБ)" : 8
    "Вільний запас у FAT32 (МіБ)" : 158
    "Коренева ФС ext4 із метаданими (МіБ)" : 22
    "Вільний запас у ext4 (МіБ)" : 82
```

У цій збірці перевірено таблицю розділів, FAT32, побітову відповідність
трьох boot-файлів та цілісність ext4. Це не замінює перевірку завантаження.
Контрольна сума конкретного образу від 5 грудня 2026 року:

```text
99285ca214b6daafe1aa65e3ddb7fd41ed2bfeb193d6f89b7dc05be5bbdbd844
```

Після нової збірки сума може змінитися.

## 7. Запис на SD-картку

**Увага: наступна операція знищує дані на вибраному носії.** Зробіть резервну
копію та використовуйте окрему картку достатнього розміру. Не вказуйте
системний диск або окремий розділ замість усієї SD-картки.

1. Вставте картку й визначте її пристрій за розміром, моделлю та ознакою знімного носія:

   ```bash
   lsblk -o NAME,PATH,SIZE,MODEL,TRAN,RM,TYPE,MOUNTPOINTS
   ```

2. Відмонтуйте **кожен змонтований розділ саме цієї картки** через файловий
   менеджер або `sudo umount /dev/<розділ>`. Повторно перевірте `lsblk`.
3. Підставте перевірений шлях до **цілого пристрою**, наприклад `/dev/sdX`
   або `/dev/mmcblkN`. Приклади нижче не можна виконувати без заміни
   заповнювача:

   ```bash
   SD=/dev/ЗАМІНІТЬ_НА_ПЕРЕВІРЕНИЙ_ПРИСТРІЙ
   IMG="$HOME/yocto/build/tmp/deploy/images/pynq-z1/pynq-z1-image-pynq-z1.rootfs.wic"
   lsblk -o NAME,PATH,SIZE,MODEL,TRAN,RM,TYPE,MOUNTPOINTS "$SD"
   test -b "$SD" && test -r "$IMG"
   ```

4. Якщо перевірка `test` не завершилася успішно, не продовжуйте. Ще раз
   звірте пристрій та переконайтеся, що його розділи не змонтовані. Запис
   нижче додатково перевіряє тип пристрою й точки монтування:

   ```bash
   if ! test -b "$SD" || ! test -r "$IMG"; then
     echo "Пристрій або образ недоступний" >&2
   elif ! disk_type=$(lsblk -dnro TYPE "$SD"); then
     echo "Не вдалося визначити тип пристрою" >&2
   elif [ "$disk_type" != "disk" ]; then
     echo "Потрібен цілий диск, а не розділ" >&2
   elif ! mounts=$(lsblk -nrpo MOUNTPOINTS "$SD"); then
     echo "Не вдалося перевірити точки монтування" >&2
   elif [ -n "$(printf '%s' "$mounts" | tr -d '[:space:]')" ]; then
     echo "Пристрій або його розділ змонтовано" >&2
   else
     sudo dd if="$IMG" of="$SD" bs=4M conv=fsync status=progress &&
       sync &&
       sudo blockdev --flushbufs "$SD" &&
       sudo cmp -n "$(stat -Lc %s "$IMG")" "$IMG" "$SD"
   fi
   ```

5. `cmp` не виводить тексту, якщо прочитані байти збігаються; у разі помилки
   не використовуйте картку до з'ясування причини. Це контрольне зчитування
   не замінює перевірку на платі. Безпечно витягніть картку. Записаний образ
   не займає автоматично весь доступний простір картки; розширення розділу та
   ext4 — окрема операція.

Команди не виконують автоматичної перевірки особи носія. Відповідальність за
вибір правильного пристрою залишається за інженером.

## 8. Перше завантаження та приймання

1. Знеструмте плату, встановіть SD-картку та виберіть режим завантаження з SD
   згідно з документацією плати.
2. Підключіть послідовну консоль USB-UART. На хості визначте пристрій через
   `ls -l /dev/serial/by-id/` або `dmesg`, після чого відкрийте термінал на
   **115200 бод, 8N1, без керування потоком**. Наприклад, якщо встановлено
   `picocom`, виконайте
   `picocom -b 115200 --flow n --databits 8 --parity n --stopbits 1 /dev/ttyUSB0`,
   замінивши шлях на фактичний.
3. Подайте живлення та збережіть повний журнал від U-Boot до запрошення
   входу. У поточному FIT `stdout-path` вказує `serial0:115200n8`, а rootfs
   налаштовано на `ttyPS0`.
4. На ізольованому стенді для образу з `debug-tweaks` увійдіть як `root` із
   порожнім паролем. На образі без цієї опції потрібна заздалегідь налаштована
   автентифікація.
5. Перевірте на платі:

   ```sh
   uname -r
   cat /proc/cmdline
   mount | grep ' on / '
   cat /proc/partitions
   ip addr
   ps | grep '[d]ropbear'
   ```

Очікується ядро з FIT, `root=/dev/mmcblk0p2`, змонтований ext4 rootfs та
серійне запрошення входу. `eth0` налаштований на DHCP, але наявність
інтерфейсу й адреси ще залежить від ядра, device tree і мережі. Перевіряйте
SSH лише в ізольованій мережі та не залишайте порожній пароль для робочого
використання.

Якщо завантаження не вдалося, збережіть журнал і визначте останній успішний
етап: BootROM/FSBL, U-Boot, завантаження `boot.scr`/FIT, ядро або монтування
rootfs. Не підмінюйте ядро чи device tree навмання: вони мають бути сумісні
між собою та з платою.

## 9. Наступні інженерні роботи

1. Підтвердити завантаження на платі й зафіксувати серійний журнал, версії та
   контрольні суми використаних артефактів.
2. Визначити власну конфігурацію ядра та device tree і перевірити їх разом з
   Yocto rootfs. Узгодити версії ядра й модулів, якщо модулі додаватимуться.
3. Окремо інтегрувати відкритий OpenXC7 flow для PL та перевірити утворений
   boot-ланцюг. Наявний демонстраційний дизайн не є повним PYNQ base overlay.
4. Лише після стабілізації бази розглядати Python runtime, PYNQ та метадані
   overlay; налаштувати безпечну автентифікацію і політику оновлень.

Джерела: [документація Yocto Scarthgap](https://docs.yoctoproject.org/scarthgap/),
[обмеження user namespaces в Ubuntu](https://discourse.ubuntu.com/t/understanding-apparmor-user-namespace-restriction/58007),
[OpenXC7 PYNQ-Z1 demo](https://github.com/openXC7/demo-projects/tree/main/ps7-blinky-digilent-pynqz1).

## Додаток А. Створення шару

Цей додаток містить усі файли власного шару, необхідні для збірки; окремий репозиторій шару не потрібен. Виконайте блок перед розділом 4. Він створює новий каталог і зупиняється, якщо шар уже існує. Не запускайте його поверх наявного шару.

```bash
(
  set -eu
  mkdir -p "$HOME/yocto"
  LAYER="$HOME/yocto/meta-pynq-z1"
  mkdir "$LAYER"
  mkdir -p "$LAYER/conf"
  mkdir -p "$LAYER/conf/distro"
  mkdir -p "$LAYER/conf/machine"
  mkdir -p "$LAYER/conf/templates/default"
  mkdir -p "$LAYER/recipes-core/images"
  mkdir -p "$LAYER/recipes-core/util-linux"
  mkdir -p "$LAYER/recipes-core/util-linux/files"
  mkdir -p "$LAYER/recipes-devtools/bootgen"
  mkdir -p "$LAYER/recipes-devtools/bootgen/files"
  mkdir -p "$LAYER/wic"
  cat > "$LAYER/conf/distro/pynq-z1.conf" <<'PYNQ_LAYER_EOF'
require conf/distro/poky.conf

DISTRO = "pynq-z1"
DISTRO_NAME = "PYNQ-Z1 Yocto"
DISTRO_VERSION = "0.1"
DISTRO_CODENAME = "scarthgap"
PYNQ_LAYER_EOF
  cat > "$LAYER/conf/layer.conf" <<'PYNQ_LAYER_EOF'
BBPATH .= ":${LAYERDIR}"

BBFILES += "${LAYERDIR}/recipes-*/*/*.bb"
BBFILES += "${LAYERDIR}/recipes-*/*/*.bbappend"

BBFILE_COLLECTIONS += "pynqz1"
BBFILE_PATTERN_pynqz1 = "^${LAYERDIR}/"
BBFILE_PRIORITY_pynqz1 = "8"

LAYERDEPENDS_pynqz1 = "core xilinx"
LAYERSERIES_COMPAT_pynqz1 = "scarthgap"
PYNQ_LAYER_EOF
  cat > "$LAYER/conf/machine/pynq-z1.conf" <<'PYNQ_LAYER_EOF'
#@TYPE: Machine
#@NAME: Digilent PYNQ-Z1
#@DESCRIPTION: Zynq-7000 PYNQ-Z1 using a manually maintained board setup

require conf/machine/zynq-generic.conf

MACHINEOVERRIDES =. "pynq-z1:"

# Do not invoke XSA/SDT-based boot firmware generation. The initial board
# bring-up reuses the known-good PYNQ SD boot files.
XILINX_WITH_ESW = ""

PREFERRED_PROVIDER_virtual/kernel = "linux-xlnx"
PYNQ_LAYER_EOF
  cat > "$LAYER/conf/templates/default/bblayers.conf.sample" <<'PYNQ_LAYER_EOF'
BBLAYERS_CONF_VERSION = "2"

BBLAYERS ?= " \
  ##OEROOT##/meta \
  ##OEROOT##/meta-poky \
  ##OEROOT##/meta-yocto-bsp \
  ##OEROOT##/../meta-arm/meta-arm-toolchain \
  ##OEROOT##/../meta-arm/meta-arm \
  ##OEROOT##/../meta-xilinx/meta-xilinx-core \
  ##OEROOT##/../../meta-pynq-z1 \
"
PYNQ_LAYER_EOF
  cat > "$LAYER/conf/templates/default/local.conf.sample" <<'PYNQ_LAYER_EOF'
MACHINE = "pynq-z1"
DISTRO = "pynq-z1"

CONF_VERSION = "2"

# Optional: add "wic" to IMAGE_FSTYPES after staging the known-good
# BOOT.BIN, boot.scr and image.ub in tmp/deploy/images/pynq-z1/pynq-original/.
# IMAGE_FSTYPES:append = " wic"
PYNQ_LAYER_EOF
  cat > "$LAYER/recipes-core/images/pynq-z1-image.bb" <<'PYNQ_LAYER_EOF'
SUMMARY = "Minimal Yocto root filesystem for the Digilent PYNQ-Z1"
LICENSE = "MIT"

require recipes-core/images/core-image-minimal.bb

IMAGE_FSTYPES = "ext4 tar.gz"
IMAGE_FEATURES += "ssh-server-dropbear"

IMAGE_ROOTFS_SIZE = "65536"
IMAGE_ROOTFS_EXTRA_SPACE = "16384"

WKS_FILE = "pynq-z1-sd.wks"
IMAGE_BOOT_FILES = "pynq-original/BOOT.BIN;BOOT.BIN \
    pynq-original/boot.scr;boot.scr pynq-original/image.ub;image.ub"
do_image_wic[file-checksums] += "${DEPLOY_DIR_IMAGE}/pynq-original/BOOT.BIN:True \
    ${DEPLOY_DIR_IMAGE}/pynq-original/boot.scr:True \
    ${DEPLOY_DIR_IMAGE}/pynq-original/image.ub:True"
PYNQ_LAYER_EOF
  cat > "$LAYER/recipes-core/util-linux/files/0001-lsfd-parenthesize-bsearch-key.patch" <<'PYNQ_LAYER_EOF'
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
PYNQ_LAYER_EOF
  cat > "$LAYER/recipes-core/util-linux/util-linux_2.40.4.bbappend" <<'PYNQ_LAYER_EOF'
FILESEXTRAPATHS:prepend := "${THISDIR}/files:"

SRC_URI:append:class-native = " file://0001-lsfd-parenthesize-bsearch-key.patch"
PYNQ_LAYER_EOF
  cat > "$LAYER/recipes-devtools/bootgen/bootgen_2026.1.bbappend" <<'PYNQ_LAYER_EOF'
FILESEXTRAPATHS:prepend := "${THISDIR}/files:"

SRC_URI:append:class-native = " file://0001-cdo-load-cast-raw-data-to-char-pointer.patch"
PYNQ_LAYER_EOF
  cat > "$LAYER/recipes-devtools/bootgen/files/0001-cdo-load-cast-raw-data-to-char-pointer.patch" <<'PYNQ_LAYER_EOF'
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
PYNQ_LAYER_EOF
  cat > "$LAYER/wic/pynq-z1-sd.wks" <<'PYNQ_LAYER_EOF'
# The PYNQ U-Boot runs boot.scr from the first partition; the FIT image uses
# /dev/mmcblk0p2 as its root filesystem.
part /boot --source bootimg-partition --ondisk mmcblk0 --fstype=vfat --mkfs-extraopts="-S 512 -F 32" --label boot --active --align 4 --size 128
part / --source rootfs --ondisk mmcblk0 --fstype=ext4 --label rootfs --align 4

bootloader --ptable msdos
PYNQ_LAYER_EOF
)
```
