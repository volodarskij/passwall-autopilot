# Установка с нуля

Путь от голого OpenWrt до самоуправляемого шлюза. Время: ~30–40 минут.

## 0. Что нужно

- Роутер или SBC на **OpenWrt 22.03+** (лучше 23.05+), архитектура с пакетами passwall2 (aarch64, x86_64, mipsel и т.д.), от ~256 МБ RAM (xray + geoip прожорливы).
- **Подписка**, отдающая `vless://` ссылки с `security=reality` — Remnawave, Marzban, 3x-ui и совместимые панели. Обычная ссылка вида `https://sub.example.com/<token>`. Подписок может быть несколько.
- SSH-доступ на роутер (`ssh root@192.168.1.1`).

## 1. Установить Passwall2

В LuCI это пакет `luci-app-passwall2`. Если его нет в стандартных фидах — подключите фид проекта [openwrt-passwall](https://github.com/xiaorouji/openwrt-passwall2):

```sh
# на роутере
. /etc/openwrt_release

# ключ репозитория
wget -O passwall.pub https://master.dl.sourceforge.net/project/openwrt-passwall-build/passwall.pub
opkg-key add passwall.pub

# фиды (подставится ваша архитектура; для 24.10 замените packages-23.05 на packages-24.10)
for feed in passwall_luci passwall_packages passwall2; do
  echo "src/gz $feed https://master.dl.sourceforge.net/project/openwrt-passwall-build/releases/packages-23.05/$DISTRIB_ARCH/$feed" >> /etc/opkg/customfeeds.conf
done

opkg update
opkg install luci-app-passwall2 xray-core
opkg install curl ca-bundle coreutils-timeout
```

> На OpenWrt 24.10+ с apk вместо opkg команды отличаются — смотрите README самого openwrt-passwall2, там всегда актуальный способ.

Проверка: в LuCI появился пункт **Services → PassWall 2**.

## 2. Проверить passwall2 руками (важно!)

Прежде чем автоматизировать — убедитесь, что passwall2 вообще работает у вас:

1. LuCI → PassWall 2 → Node List → **Add** → вставьте одну `vless://` ссылку из вашей подписки (кнопка импорта из буфера).
2. На главной странице PassWall 2 выберите эту ноду, включите passwall2.
3. С устройства за роутером откройте `https://2ip.ru` — IP должен смениться на IP ноды.

Если этот шаг не работает — автопилот его не починит. Сначала добейтесь рабочего passwall2.

## 3. Залить скрипты

С ПК:

```sh
scp scripts/*.sh root@192.168.1.1:/root/
scp setup.sh root@192.168.1.1:/root/
scp config/vless_autopilot.conf.example root@192.168.1.1:/root/vless_autopilot.conf
# опционально, если нужен Telegram-бот:
scp openwrt/vless_tg_bot.init root@192.168.1.1:/etc/init.d/vless_tg_bot
```

## 4. Заполнить конфиг

На роутере: `vi /root/vless_autopilot.conf`

```sh
SUBS="
MAIN|https://sub.example.com/ваш-токен
ALT|https://subs.другая-панель.com/ваш-токен
"
HWID="openwrt-home-0001"      # придумайте один раз и не меняйте
TG_TOKEN=''                    # опционально, см. шаг 7
TG_CHAT=''
```

- `MAIN`/`ALT` — короткие латинские префиксы, из них строятся имена нод (`MAIN_Germany`, `ALT_Finland_2`…). Подписок — сколько угодно, по одной на строку.
- **HWID**: панели считают устройства на подписку. Повторное использование одного id не сжигает новый слот, а вот смена id — сжигает.

```sh
chmod 600 /root/vless_autopilot.conf
```

## 5. Запустить setup

```sh
sh /root/setup.sh
```

Скрипт создаст в конфиге passwall2:
- `pw_anchor` — слот одиночной ноды (ручное переключение + аварийный пин),
- `myshunt` — шунт, направляющий весь трафик в балансер,
- SOCKS-инбаунд на `:1070` через балансер (тест-путь монитора),
- cron-задания (монитор /3 мин, refresh /30 мин, sync /час).

Сам балансер `bal_foreign` и его члены появятся после первого refresh.

## 6. Первый запуск

**Строго detached** — рестарт passwall2 сбрасывает conntrack и убивает форграунд-процесс вашей SSH-сессии:

```sh
setsid /root/vless_sub_refresh.sh >/tmp/log/vless_sub_refresh.log 2>&1 &
```

Через 3–4 минуты (geoip грузится долго):

```sh
tail /tmp/log/vless_sub_refresh.log     # "pool swapped: NN fresh nodes"
tail /tmp/log/vless_balancer.log        # "synced OK: members=..."
ls /root/vless_nodes/                   # список нод
curl -x socks5h://127.0.0.1:1070 -o /dev/null -w '%{http_code}\n' https://www.google.com/generate_204
```

`204` — всё работает. Дальше система живёт сама.

Хотите проверить парсинг подписки без каких-либо изменений — `DRYRUN=1 sh /root/vless_sub_refresh.sh` (только скачает и покажет, что распарсилось).

## 7. Telegram (опционально)

1. Создайте бота у [@BotFather](https://t.me/BotFather) → получите токен.
2. Узнайте свой числовой id у [@userinfobot](https://t.me/userinfobot).
3. Впишите оба в `/root/vless_autopilot.conf` (`TG_TOKEN`, `TG_CHAT`).

Алерты монитора заработают сразу. Для интерактивного бота дополнительно:

```sh
chmod +x /etc/init.d/vless_tg_bot
/etc/init.d/vless_tg_bot enable
/etc/init.d/vless_tg_bot start
```

Напишите боту `/start` — придёт панель с кнопками (Status / Scan / выбор ноды / Logs). Ручной выбор ноды включает MANUAL-режим (шунт идёт мимо балансера через выбранную ноду); кнопка **Auto** возвращает балансер. MANUAL сам слетает через 2 часа или после двух подряд отказов выбранной ноды.

## 8. Что где лежит

| Путь | Что |
|------|-----|
| `/root/vless_autopilot.conf` | ваш конфиг (секреты, chmod 600) |
| `/root/vless_nodes/` | текущий пул нод (файл = нода) |
| `/root/vless_nodes.bak/` | пул до последнего swap |
| `/tmp/log/vless_*.log` | все логи (tmpfs, чистятся ребутом) |
| `/tmp/vless_fallback_pinned` | маркер аварийного пина (снимается сам) |
| `/etc/crontabs/root` | cron-задания |

## Troubleshooting

**`ABORT: only N staged` в refresh-логе** — подписка отдала слишком мало нод. Проверьте URL: `curl -A Shadowrocket -H "x-hwid: ваш-hwid" "https://sub..."` — должен вернуться base64 или список `vless://`. Если панель отвечает "App not supported" — она фильтрует по User-Agent, напишите провайдеру.

**`curate produced 0 members`** — ни одна нода пула не прошла live-пробу. Обычно это тотальный аутедж провайдера или блокировка Reality на аплинке. Проверьте одну ноду вручную через шаг 2.

**:1070 не поднимается** — `logread | grep passwall`, и проверьте `uci show passwall2 | grep socks`.

**Всё сломалось, хочу руками** — LuCI → PassWall 2 никуда не делся: выберите любую ноду `Bal_*` напрямую как основную. Автопилот вернёт себе управление при следующем здоровом sync (или закомментируйте его cron-строки).
