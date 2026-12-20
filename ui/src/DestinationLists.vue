<script setup lang="ts">
import { ref } from 'vue'
import type { DestinationList } from './draft'
import { gatewayActions } from './draft'

const lists = defineModel<DestinationList[]>({ required: true })
const props = defineProps<{ isp: { link: { id: string }; title: string }[] }>()
const fileError = ref('')
const added = ref('')

function label(target: string) {
  if (target === 'block' || target === 'direct' || target === 'tunnel') return gatewayActions[target]
  return props.isp.find(route => route.link.id === target)?.title ?? 'Выход удалён'
}

function add() {
  added.value = crypto.randomUUID()
  lists.value.push({ id: added.value, name: '', target: 'block', cidrs: '', urls: '' })
}

async function importFile(event: Event, list: DestinationList) {
  const input = event.target as HTMLInputElement
  const file = input.files?.[0]
  if (!file) return
  input.value = ''
  fileError.value = ''
  if (file.size > 256 * 1024) {
    fileError.value = 'Размер файла превышает 256 КБ.'
    return
  }
  try {
    const text = (await file.text()).replace(/#.*/g, '').trim()
    const merged = [list.cidrs, text].filter(Boolean).join('\n')
    if (!text || merged.length > 16384) {
      fileError.value = 'Проверьте содержимое файла. Допустимо до 16 384 символов в списке.'
      return
    }
    list.cidrs = merged
  } catch {
    fileError.value = 'Не удалось прочитать файл.'
  }
}
</script>

<template>
  <fieldset>
    <legend>Именованные списки назначений</legend>
    <p class="draft-note">Приоритет от высокого к низкому — BLOCK, принудительный VPN, ISP, обычный список и действие по умолчанию. DIRECT использует обычный список.</p>
    <details v-for="(list, index) in lists" :key="list.id" class="destination-list" :open="list.id === added">
      <summary>{{ list.name || 'Список ' + (index + 1) }} → {{ label(list.target) }}</summary>
      <label>Имя списка
        <input v-model="list.name" required maxlength="60" placeholder="Рабочие сервисы">
      </label>
      <label>Выход списка
        <select v-model="list.target">
          <option v-for="(label, action) in gatewayActions" :key="action" :value="action">{{ label }}</option>
          <option v-for="({ link, title }, i) in isp" :key="link.id" :value="link.id">ISP #{{ i + 1 }} · {{ title }}</option>
        </select>
      </label>
      <label>IPv4 и CIDR
        <textarea v-model="list.cidrs" rows="3" maxlength="16384" placeholder="203.0.113.8, 198.51.100.0/24" />
      </label>
      <label>Добавить из файла
        <input type="file" accept=".txt,.csv,text/plain" @change="importFile($event, list)">
      </label>
      <label v-if="list.target in gatewayActions || list.urls">HTTPS-источники
        <textarea v-model="list.urls" rows="2" maxlength="4096" placeholder="https://example.org/routes.txt" />
      </label>
      <p v-else class="draft-note">ISP поддерживает только TCP и статические адреса.</p>
      <button type="button" class="draft-button danger" @click="lists.splice(index, 1)">Удалить список</button>
    </details>
    <p v-if="fileError" data-tone="warn" role="alert">{{ fileError }}</p>
    <button type="button" class="draft-button primary" @click="add">Добавить список</button>
    <p v-if="lists.length" class="draft-note">Имена хранятся в этом браузере. В конфиге адреса объединяются по выходам. Содержимое HTTPS-источников загружается при запуске шлюза.</p>
  </fieldset>
</template>
