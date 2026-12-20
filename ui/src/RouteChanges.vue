<script setup lang="ts">
import { computed, ref } from 'vue'

type Change = { destination: string; before: [string, string]; after: [string, string]; blocked: boolean }
export type RoutePreview = { external: boolean; rows: Change[]; beforeDefault: string; afterDefault: string }
const props = defineProps<{ preview: RoutePreview }>()
const blocked = computed(() => props.preview.rows.filter(row => row.blocked))
const onlyBlocked = ref(false)
const filtered = computed(() => onlyBlocked.value ? blocked.value : props.preview.rows)
const limit = ref(20)

function transitions(row: Change) {
  const [tcp, other] = row.before
  const [nextTcp, nextOther] = row.after
  if (tcp === other && nextTcp === nextOther) return [{ protocol: 'Все', from: tcp, to: nextTcp }]
  return [
    { protocol: 'TCP', from: tcp, to: nextTcp },
    { protocol: 'UDP и прочие', from: other, to: nextOther },
  ].filter(item => item.from !== item.to)
}
</script>

<template>
  <section class="route-changes" aria-labelledby="change-heading">
    <h3 id="change-heading">Изменения маршрутизации</h3>
    <p v-if="preview.external" data-tone="warn">
      Предварительный расчёт без HTTPS-списков черновика. После загрузки возможны другие выходы и блокировки.
    </p>
    <p>По умолчанию · {{ preview.beforeDefault }}<template v-if="preview.beforeDefault !== preview.afterDefault"> → {{ preview.afterDefault }}</template></p>
    <p v-if="!preview.rows.length">{{ preview.external ? 'В статических правилах изменений не выявлено.' : 'Действия правил для адресов не изменятся.' }}</p>
    <template v-else>
      <div class="draft-actions">
        <button type="button" class="draft-button" :aria-pressed="!onlyBlocked" @click="onlyBlocked = false; limit = 20">
          Все диапазоны · {{ preview.rows.length }}
        </button>
        <button type="button" class="draft-button" :disabled="!blocked.length" :aria-pressed="onlyBlocked" @click="onlyBlocked = true; limit = 20">
          Новые блокировки · {{ blocked.length }}
        </button>
      </div>
      <div class="change-rows">
        <div v-for="row in filtered.slice(0, limit)" :key="row.destination" class="change-row">
          <strong>{{ row.destination }}</strong>
          <div v-for="item in transitions(row)" :key="item.protocol">
            <span>{{ item.protocol }}</span> {{ item.from }} → <b :data-tone="item.to === 'BLOCK' ? 'warn' : 'ok'">{{ item.to }}</b>
          </div>
        </div>
        <button v-if="filtered.length > limit" type="button" class="draft-button" @click="limit += 20">Показать ещё</button>
      </div>
    </template>
    <small>Сравниваются действия правил IPv4 и номера ISP. Смена сервера или профиля внутри выхода не учитывается.</small>
  </section>
</template>
