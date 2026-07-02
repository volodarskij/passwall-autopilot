# passwall-autopilot

Самоуправляемый VPN-шлюз на OpenWrt: **Passwall2 + Xray-балансер + автообновление нод из подписок**. Один раз настраиваешь роутер — дальше система сама держит туннель живым: обновляет пул нод из подписок, курирует членов балансера, а при полном отказе сама чинится по эскалации и шлёт алерт в Telegram.

Проверено в бою на NanoPi R7S (OpenWrt 23.05), месяцы работы без ручного вмешательства.

## Что умеет

- **Балансировка**: весь foreign-трафик идёт через нативный `_balancing`-узел Xray (leastLoad + burstObservatory, 8 живых нод из пула). Умерла нода — балансер сам перекидывает на живую за секунды.
- **Автообновление подписок** (каждые 30 мин): парсит `vless://` Reality-ссылки из любого числа подписок (Remnawave, Marzban и т.п.), выкидывает домашние/ближние выходы (RU/BY/KZ), атомарно подменяет пул. Плохая выдача подписки не рушит пул — старые ноды сохраняются.
- **Курирование балансера** (ежечасно + после каждого refresh): живые члены остаются, мёртвые выкидываются со штрафом, новые добираются по рангу (стабильность класса → штраф за недавнюю смерть → ICMP-пинг). Перезапуск passwall2 только если состав реально изменился.
- **Мониторинг + самолечение** (каждые 3 мин): при 2 подряд отказах — эскалация: обновить пул → принудительно перепробовать всех членов → запинить одну живую ноду напрямую → красный алерт. Пин снимается автоматически при следующем здоровом sync.
- **Telegram** (опционально): алерты + бот с inline-клавиатурой (статус, скан пула, ручное переключение ноды, логи).

## Архитектура

```
устройства ──► OpenWrt (transparent proxy, passwall2)
                  │
                  ▼
             myshunt (_shunt) ── default_node ──► bal_foreign (_balancing, leastLoad)
                  │                                   │  8 членов bal_m_* из пула
                  │ (аварийный пин)                   ▼
                  └────────► pw_anchor (одна нода)   /root/vless_nodes/  ◄── подписки
                                                          ▲
SOCKS5 :1070 ────► bal_foreign                       vless_sub_refresh.sh (cron 30м)
(тест-путь монитора + ручной прокси)
```

| Скрипт | Роль |
|--------|------|
| `vless_sub_refresh.sh` | пул нод из подписок, каждые 30 мин, атомарно и идемпотентно |
| `vless_balancer_sync.sh` + `_lib` | курирование членов балансера, rollback при плохом reload |
| `vless_monitor.sh` | health-check пути :1070, спавнит emergency при 2 FAIL |
| `vless_emergency_refresh.sh` | эскалация: refresh → re-probe → пин одной ноды → алерт |
| `vless_lib.sh` | общие хелперы + читает конфиг `/root/vless_autopilot.conf` |
| `tg_bot.sh` (опц.) | Telegram-бот управления |

## Быстрый старт

1. **Требования**: роутер/SBC на OpenWrt 22.03+, ~256 МБ RAM, установленный `luci-app-passwall2`, и хотя бы одна подписка, отдающая `vless://` Reality-ссылки.
2. Полный пошаговый гайд установки: **[docs/INSTALL.md](docs/INSTALL.md)**
3. Как подключить свои устройства к готовому шлюзу: **[docs/CONNECT.md](docs/CONNECT.md)**

TL;DR:

```sh
# на ПК
scp scripts/*.sh root@192.168.1.1:/root/
scp config/vless_autopilot.conf.example root@192.168.1.1:/root/vless_autopilot.conf
scp setup.sh root@192.168.1.1:/root/

# на роутере
vi /root/vless_autopilot.conf      # вписать подписки, HWID, (опц.) Telegram
sh /root/setup.sh                  # создаёт uci-секции + cron
setsid /root/vless_sub_refresh.sh >/tmp/log/vless_sub_refresh.log 2>&1 &   # первый запуск
# через ~3-4 минуты:
curl -x socks5h://127.0.0.1:1070 -o /dev/null -w '%{http_code}\n' https://www.google.com/generate_204
# 204 = работает
```

## Диагностика

```sh
tail -f /tmp/log/vless_monitor.log        # health-check и фейловеры
tail -f /tmp/log/vless_sub_refresh.log    # обновление пула
tail -f /tmp/log/vless_balancer.log       # курирование членов
tail -f /tmp/log/vless_emergency.log      # аварийные запуски
ls /root/vless_nodes/                     # текущий пул нод
uci get passwall2.myshunt.default_node    # bal_foreign = норма; pw_anchor = аварийный пин
```

## Важные грабли (уже разложены за вас)

- **Никогда не `set -e`** в этих скриптах: под busybox ash это убивает монитор ровно в момент отказа прокси (проверено болью — 2.5 суток молчаливой заморозки).
- **`/etc/init.d/passwall2 restart` по SSH** роняет вашу же SSH-сессию (сброс conntrack) и убивает скрипт на середине. Поэтому всё, что перезапускает passwall2, запускается из cron или через `setsid ... &`. Для ручного теста скриптов есть `DRYRUN=1`.
- **Не удаляйте `/tmp/etc/passwall2`** при рестарте — это форсит полную пересборку geoip/geosite nftset (~3.5 мин вместо ~2).
- **HWID**: панели типа Remnawave считают устройства на подписку. Один раз придумайте id и никогда не меняйте.

## Лицензия

MIT. Используйте на своей инфраструктуре и в рамках законов своей юрисдикции.
