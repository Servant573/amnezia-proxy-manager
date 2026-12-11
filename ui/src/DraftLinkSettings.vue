<script setup lang="ts">
import { ref } from 'vue'
import { readProfile } from './profile'
import type { DraftLink, LinkSettings, Protocol } from './draft'

const props = defineProps<{ link: DraftLink; protocols: Protocol[] }>()
const emit = defineEmits<{ save: [settings: LinkSettings]; remove: [] }>()
const protocol = ref(props.link.protocol)
const host = ref(props.link.host)
const port = ref<number | ''>(props.link.port ?? '')
const mtuMode = ref(props.link.mtu === null ? 'auto' : 'manual')
const mtu = ref<number | ''>(props.link.mtu ?? '')
const profileMtu = ref(props.link.profileMtu)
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
    host: host.value.trim(),
    port: port.value === '' ? null : port.value,
    mtu: protocol.value === 'AmneziaWG' && mtuMode.value === 'manual' && mtu.value !== '' ? mtu.value : null,
    profileMtu: protocol.value === 'AmneziaWG' ? profileMtu.value : null,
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
      Адрес назначения
      <input v-model.trim="host" type="text" pattern="[A-Za-z0-9._:\-]+" placeholder="Домен или IP" maxlength="253">
    </label>
    <label>
      Порт
      <input v-model="port" type="number" min="1" max="65535" step="1">
    </label>
    <template v-if="protocol === 'AmneziaWG'">
      <label>
        Режим MTU
        <select v-model="mtuMode">
          <option value="auto">Авто</option>
          <option value="manual">Вручную</option>
        </select>
      </label>
      <label v-if="mtuMode === 'manual'">
        MTU
        <input v-model="mtu" type="number" min="576" max="9000" step="1" required>
      </label>
      <p v-else class="draft-note">
        {{ profileMtu === null ? 'MTU рассчитает awg-quick при запуске.' : 'MTU по профилю — ' + profileMtu }}
      </p>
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
          >Убрать MTU профиля</button>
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
