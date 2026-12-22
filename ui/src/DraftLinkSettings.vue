<script setup lang="ts">
import { ref } from 'vue'
import { readProfile } from './profile'
import type { DraftLink, LinkSettings, Protocol } from './draft'

const props = defineProps<{ link: DraftLink; isp: boolean; protocols: Protocol[] }>()
const emit = defineEmits<{ save: [settings: LinkSettings]; remove: [] }>()
const protocol = ref(props.link.protocol)
const host = ref(props.link.host)
const port = ref<number | ''>(props.link.port ?? '')
const ispCidrs = ref(props.link.ispCidrs ?? '')
const ispAuth = ref(props.link.ispAuth ?? false)
const mtuMode = ref<Exclude<LinkSettings['mtu'], number | null> | 'manual' | 'inherit'>(typeof props.link.mtu === 'number' ? 'manual' : props.link.mtu ?? 'inherit')
const mtu = ref<number | ''>(typeof props.link.mtu === 'number' ? props.link.mtu : '')
const profileMtu = ref(props.link.profileMtu)
const zapret2 = ref(props.link.zapret2Queue != null)
const zapret2Queue = ref<number | ''>(props.link.zapret2Queue ?? 200)
const profileInput = ref<HTMLInputElement | null>(null)
const profileNotice = ref('')
const readingProfile = ref(false)
const saved = ref(false)

async function importProfile() {
  const input = profileInput.value
  if (!input || !input.value.trim()) return
  const value = input.value
  input.value = ''
  readingProfile.value = true
  profileNotice.value = ''
  saved.value = false
  try {
    profileMtu.value = (await readProfile(value)).mtu
    if (profileMtu.value === null) profileNotice.value = 'В профиле нет допустимого MTU.'
  } catch {
    profileNotice.value = 'Не удалось прочитать профиль AmneziaWG.'
  } finally {
    readingProfile.value = false
  }
}

function save() {
  if (readingProfile.value) return
  emit('save', {
    protocol: protocol.value,
    ...(props.isp ? { ispCidrs: ispCidrs.value.trim(), ispAuth: ispAuth.value } : {}),
    host: host.value.trim(),
    port: port.value === '' ? null : port.value,
    mtu: protocol.value !== 'AmneziaWG' || mtuMode.value === 'inherit' ? null : mtuMode.value === 'manual'
      ? (mtu.value === '' ? null : mtu.value) : mtuMode.value,
    profileMtu: protocol.value === 'AmneziaWG' ? profileMtu.value : null,
    zapret2Queue: protocol.value === 'AmneziaWG' && props.link.source === 'gateway'
      && zapret2.value && zapret2Queue.value !== '' ? zapret2Queue.value : null,
  })
  saved.value = true
}
</script>

<template>
  <form class="draft-form" @submit.prevent="save" @input="saved = false">
    <label>
      Протокол
      <select v-model="protocol">
        <option v-for="option in protocols" :key="option">{{ option }}</option>
      </select>
    </label>
    <label>
      {{ isp ? 'Адрес ISP-прокси' : 'Адрес назначения' }}
      <input v-model.trim="host" :required="isp" type="text" pattern="[A-Za-z0-9._:\-]+" placeholder="Домен или IP" maxlength="253">
    </label>
    <label>
      Порт
      <input v-model="port" :required="isp" type="number" min="1" max="65535" step="1">
    </label>
    <template v-if="isp">
      <label>
        Через этот прокси · IPv4 или CIDR
        <textarea v-model="ispCidrs" rows="4" maxlength="16384" placeholder="203.0.113.10, 198.51.100.0/24" />
      </label>
      <p class="draft-note">Можно оставить пустым и назначить именованный список в «Конфиг APM».</p>
      <label><span><input v-model="ispAuth" class="inline-checkbox" type="checkbox"> Нужны логин и пароль</span></label>
      <p v-if="ispAuth" class="draft-note">Введите их в окне «Конфиг APM». В черновике они не сохраняются.</p>
      <p class="draft-note">Только TCP. Остальные протоколы и соединения при отказе прокси блокируются. Принудительный VPN имеет приоритет.</p>
    </template>
    <template v-if="protocol === 'AmneziaWG'">
      <template v-if="link.source === 'gateway'">
        <label><span><input v-model="zapret2" class="inline-checkbox" type="checkbox"> Профиль zapret2 для туннеля</span></label>
        <label v-if="zapret2">
          Очередь NFQUEUE
          <input v-model="zapret2Queue" type="number" min="0" max="65535" step="1" required>
        </label>
        <p v-if="zapret2" class="draft-note">Укажите очередь настроенного nfqws2 на шлюзе.</p>
      </template>
      <label>
        Режим MTU
        <select v-model="mtuMode">
          <option value="inherit">Оставить текущую настройку</option>
          <option value="profile">По профилю</option>
          <option value="auto">Авто · по маршруту</option>
          <option value="adaptive">Адаптивный · проверка DF</option>
          <option value="manual">Вручную</option>
        </select>
      </label>
      <label v-if="mtuMode === 'manual'">
        MTU
        <input v-model="mtu" type="number" min="576" max="9000" step="1" required>
      </label>
      <p v-else-if="mtuMode === 'inherit'" class="draft-note">При применении на тех же интерфейсах сохранится WG_MTU шлюза. Для нового конфига используется профиль.</p>
      <p v-else-if="mtuMode === 'auto'" class="draft-note">awg-quick рассчитает MTU по маршруту, игнорируя значение из ссылки.</p>
      <p v-else-if="mtuMode === 'adaptive'" class="draft-note">
        APM проверяет DF до 1.1.1.1 через VPN при запуске и в фоне. Повторные потери крупных пакетов снижают MTU. После стабилизации APM проверит повышение.
      </p>
      <p v-else class="draft-note">MTU из ссылки, при отсутствии — расчёт по маршруту.</p>
      <p v-if="profileMtu !== null" class="draft-note">Прочитано из профиля для справки — {{ profileMtu }} байт.</p>
      <details class="profile-input">
        <summary>MTU из профиля AmneziaWG</summary>
        <label>
          Ссылка VPN_LINK
          <input ref="profileInput" type="password" placeholder="vpn://…" autocomplete="off" :disabled="readingProfile">
        </label>
        <div class="draft-actions">
          <button type="button" class="draft-button" :disabled="readingProfile" @click="importProfile">Прочитать MTU</button>
          <button
            v-if="profileMtu !== null" type="button" class="draft-button" :disabled="readingProfile"
            @click="profileMtu = null; profileNotice = ''; saved = false"
          >Скрыть значение</button>
        </div>
        <p v-if="profileNotice" class="draft-note" role="status">{{ profileNotice }}</p>
      </details>
    </template>
    <div class="draft-actions">
      <button type="submit" class="draft-button primary" :disabled="readingProfile">Сохранить параметры</button>
      <button type="button" class="draft-button danger" @click="emit('remove')">Удалить связь</button>
    </div>
    <p v-if="saved" class="draft-note" role="status">Параметры обновлены.</p>
  </form>
</template>
