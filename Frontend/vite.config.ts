import { defineConfig, loadEnv } from 'vite'
import react from '@vitejs/plugin-react'
import tailwindcss from '@tailwindcss/vite'

// En desarrollo Vite hace de proxy y reescribe /api -> / (mismo origen). En el
// build para GitHub Pages el frontend vive en /CatchThemAll/ y llama a la API de
// Render por VITE_API_BASE_URL (CORS habilitado en SecurityConfig).
export default defineConfig(({ command, mode }) => {
  const env = loadEnv(mode, process.cwd(), '')
  const target = env.VITE_API_PROXY_TARGET || 'http://localhost:8080'
  const proxy = {
    '/api': {
      target,
      changeOrigin: true,
      rewrite: (path: string) => path.replace(/^\/api/, ''),
    },
  }

  return {
    // En dev se sirve en la raiz (localhost:5173); el build va al project page
    // de GitHub Pages: https://asiercl.github.io/CatchThemAll/
    base: command === 'build' ? '/CatchThemAll/' : '/',
    plugins: [react(), tailwindcss()],
    server: {
      port: 5173,
      proxy,
    },
    // `vite preview` tambien proxya para poder probar un build sin CORS.
    preview: {
      port: 4173,
      proxy,
    },
  }
})
