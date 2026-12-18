import { defineConfig } from 'vitest/config'
import react from '@vitejs/plugin-react'
import { viteSingleFile } from 'vite-plugin-singlefile'

// SINGLE=1 이면 모든 자원을 index.html 한 파일로 묶는다(아티팩트 배포용).
export default defineConfig({
  base: './',
  plugins: process.env.SINGLE === '1' ? [react(), viteSingleFile()] : [react()],
  test: {
    environment: 'node',
    env: { TZ: 'Asia/Seoul' },
  },
})
