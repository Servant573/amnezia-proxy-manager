export type Section = 'checks' | 'settings' | 'events' | 'metrics'
export type NodeId = `isp-${number}` | 'client' | 'gateway' | 'direct' | 'vpn' | 'block'
export type Scenario = 'intermittent' | 'healthy'
export type Tone = 'ok' | 'warn' | 'neutral'
export type DetailRow = [label: string, value: string, tone?: Tone]

export type GatewayNode = {
  id: NodeId
  title: string
  role: string
  ispNumber?: number
  zapret?: { text: string; tone: Tone }
  location: string
  status: string
  tone: Tone
  details: Record<Section, DetailRow[]>
}

export function topology(scenario: Scenario): GatewayNode[] {
  const interrupted = scenario === 'intermittent'
  return [
    {
      id: 'client', title: 'Устройство', role: 'Вход', location: 'Профиль AmneziaWG',
      status: 'Есть handshake', tone: 'ok',
      details: {
        checks: [['Последний handshake', '18:42:24 UTC'], ['Входящий интерфейс', 'awg-in']],
        settings: [['Протокол', 'AmneziaWG'], ['Профиль', 'Демо-клиент']],
        events: [['18:42:24 UTC', 'Получен handshake']],
        metrics: [['Принято', '12,4 МБ'], ['Отправлено', '86,2 МБ']],
      },
    },
    {
      id: 'gateway', title: 'APM-шлюз', role: 'Политика', location: 'VPS 1 · awg-in',
      status: 'Правила активны', tone: 'ok',
      details: {
        checks: [['Транзит IPv4', 'Активен', 'ok'], ['Транзит IPv6', 'Блокируется']],
        settings: [['Приоритет', 'Принудительный VPN'], ['Из списка', 'DIRECT'], ['По умолчанию', 'VPN']],
        events: [['18:40:52 UTC', 'Политика применена']],
        metrics: [['Через VPN', '71,3 МБ'], ['Напрямую', '14,9 МБ']],
      },
    },
    {
      id: 'direct', title: 'Прямой выход', role: 'DIRECT', location: 'VPS 1 · eth0',
      status: 'Действие активно', tone: 'neutral',
      details: {
        checks: [['Замер', 'Нет данных']],
        settings: [['Действие', 'DIRECT'], ['Интерфейс', 'eth0']],
        events: [['18:40:52 UTC', 'Загружено правило DIRECT']],
        metrics: [['Через eth0', '14,9 МБ']],
      },
    },
    {
      id: 'vpn', title: 'Туннель VPN', role: 'VPN', location: 'VPS 1 → VPS 2',
      zapret: { text: 'Вкл', tone: 'ok' },
      status: interrupted ? 'Были перебои' : 'Все пробы ответили', tone: interrupted ? 'warn' : 'ok',
      details: {
        checks: [
          ['zapret2', 'Подключён · NFQUEUE 200', 'ok'],
          ['Последний handshake', '18:42:24 UTC', 'ok'],
          ['UDP DNS', interrupted ? '25 из 30 ответили' : '30 из 30 ответили', interrupted ? 'warn' : 'ok'],
          ['HTTPS', interrupted ? '25 из 30 ответили' : '30 из 30 ответили', interrupted ? 'warn' : 'ok'],
        ],
        settings: [['Интерфейс на VPS 1', 'awg-out'], ['MTU', '1376'], ['VPN_LINK', '••••••••'], ['При отказе', 'Блокировка']],
        events: interrupted ? [
          ['18:42:26 UTC', 'DNS и HTTPS снова отвечают', 'ok'],
          ['18:42:11 UTC', 'DNS и HTTPS · первые таймауты', 'warn'],
        ] : [['18:42:26 UTC', 'Замер завершён без таймаутов', 'ok']],
        metrics: [
          ['Окно замера', '90 с'], ['UDP DNS', interrupted ? '25/30' : '30/30'],
          ['HTTPS', interrupted ? '25/30' : '30/30'], ['Принято', '71,3 МБ'], ['Отправлено', '10,1 МБ'],
        ],
      },
    },
    {
      id: 'block', title: 'Блокировка', role: 'BLOCK', location: 'VPS 1 · политика',
      status: 'Действие политики', tone: 'neutral',
      details: {
        checks: [['Действие', 'Пакеты блокируются']],
        settings: [['Действие', 'BLOCK'], ['Область', 'Назначения по правилу']],
        events: [['18:40:52 UTC', 'Доступно действие BLOCK']],
        metrics: [['Счётчики', 'Нет данных']],
      },
    },
  ]
}
