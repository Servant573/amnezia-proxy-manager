# amnezia-proxy-manager

Linux CLI для AmneziaWG VPN и локальных HTTP/SOCKS-прокси через 3proxy.
VPN и proxy можно запускать вместе или отдельно; поддерживаются выборочные
маршруты и полный IPv4-туннель. Основная команда — `apm`.

[Режим шлюза](docs/CONFIGURATION.md#режим-шлюза) направляет входящий
VPN-трафик через второй туннель, напрямую или блокирует его по списку IPv4/CIDR.
Для отдельных IPv4-адресов и подсетей можно выбрать
[ISP-прокси в редакторе схемы](ui/README.md#маршруты-через-isp-прокси) (TCP через SOCKS5 или HTTP CONNECT).
[Установка шлюза онлайн и офлайн](docs/INSTALLATION.md#установка-шлюза).

## Быстрый старт

Установите [зависимости](docs/REFERENCE.md#зависимости), затем программу:

```bash
make install
```

При стандартной установке от root на VPS команда `apm` сразу доступна через
`/usr/local/bin/apm`. Для обычного пользователя, если `~/.local/bin` отсутствует
в `PATH`, выполните `export PATH="$HOME/.local/bin:$PATH"`.

Создайте конфиг:

```bash
apm config init
```

Заполните параметры VPN и upstream-прокси для выбранного режима.
[Все параметры, значения по умолчанию и примеры конфигурации](docs/CONFIGURATION.md).

```bash
apm config validate
apm doctor
sudo -v
apm start
```

`start` работает в терминале; `Ctrl+C` останавливает менеджер.
Из другого терминала доступны `status`, `logs` и `stop`.
Установка и обновление описаны в [инструкции](docs/INSTALLATION.md).
Изменения конфига применяются через `restart`. Конфиг содержит секреты:
сохраняйте права `600` и не добавляйте его в Git.

## Подключение приложений

При включённом proxy по умолчанию доступны HTTP и SOCKS:

```bash
export HTTP_PROXY=http://127.0.0.1:8081
export HTTPS_PROXY=http://127.0.0.1:8081
export ALL_PROXY=socks5h://127.0.0.1:8080
```

## Команды

| Команда | Назначение |
|---|---|
| `start` / `stop` / `restart` | Запуск, остановка, перезапуск |
| `status` / `diagnose` | Состояние и диагностика |
| `diagnose --watch [секунды]` | [RTT, потери ICMP, MTU, DNS, HTTPS и скорость VPN](docs/CONFIGURATION.md#диагностика-шлюза) |
| `gateway probe-isp <номер или all>` | Проверить внешний IPv4 и время ответа через выбранный ISP или все прокси |
| `gateway diff` | Сравнить активные правила с файлом из `--config` без применения |
| `gateway explain <IPv4> [--json]` | [Инспектор маршрутов](ui/README.md#инспектор-маршрутов) для TCP и UDP |
| `gateway history` | Последние замеры и интервалы сбоев исходящего VPN |
| `create link <имя>` | [Добавить устройство и вывести ссылку и QR-код на шлюзе](docs/CONFIGURATION.md#выдача-профиля-из-терминала) |
| `devices [--json]` | [Адреса, последнее рукопожатие и трафик устройств](docs/CONFIGURATION.md#статистика-и-отзыв-доступа) |
| `devices adopt <IP> <имя>` | Взять ручной профиль под управление APM без смены ключей |
| `devices rename <имя> <новое имя>` | Изменить имя устройства в APM |
| `devices pause <имя>`, `devices resume <имя>` | Приостановить или вернуть доступ по прежней ссылке |
| `revoke link <имя>` | Отозвать профиль устройства без перезапуска шлюза |
| `gateway snapshot` | Состояние шлюза и история замеров в JSON |
| `ui [--monitor]` | Веб-панель шлюза с редактором, пробным применением и [мониторингом VPN](ui/README.md#качество-vpn) |
| `test` | Проверка upstream-прокси |
| `logs` | Просмотр логов |
| `run [--gui] -- <команда>` | Запуск приложения в sandbox |
| `config init` | Создать конфиг без перезаписи |
| `doctor [--sandbox]` | Проверить зависимости |
| `config validate` | Офлайн-проверка конфига |
| `--help` / `--version` | Справка и версия |

## Документация

- [Установка, обновление и удаление](docs/INSTALLATION.md).
- [Конфигурация и переменные окружения](docs/CONFIGURATION.md).
- [Технический справочник: зависимости, защита, sandbox](docs/REFERENCE.md).
- [Подготовка релиза](docs/RELEASING.md).
- [Лицензия MIT](LICENSE).

## Разработка

Тесты в изолированном контейнере: `bash tests/docker.sh`.
Линтеры: `bash tests/lint.sh` (ShellCheck 0.11.0, actionlint 1.7.12).
Сетевой тест шлюза с двумя AmneziaWG-туннелями: `bash tests/gateway-netns.sh`
(нужны модуль AmneziaWG, python3-qrcode и разрешённые user/network namespaces).
