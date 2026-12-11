import { defineConfig } from 'vite'
import vue from '@vitejs/plugin-vue'

export default defineConfig({
  base: './',
  plugins: [vue()],
  build: {
    license: { fileName: 'THIRD_PARTY_LICENSES.md' },
    rolldownOptions: {
      output: {
        entryFileNames: 'assets/panel.js',
        assetFileNames: 'assets/panel[extname]',
      },
    },
  },
})
