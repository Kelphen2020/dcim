<template>
  <div class="kiosk">
    <div class="k-wrap">
      <div class="k-brand">
        <span class="k-mark">
          <svg viewBox="0 0 24 24" width="34" height="34" fill="none" stroke="currentColor" stroke-width="1.5">
            <path d="M12 2l8 4.5v11L12 22l-8-4.5v-11L12 2z" /><path d="M12 11L4 6.5M12 11l8-4.5M12 11v11" />
          </svg>
        </span>
        <div>
          <h1>DCIM 可视化大屏</h1>
          <p class="k-sub">站点展示终端 · 只读模式</p>
        </div>
      </div>

      <div class="k-state" :class="state">
        <div class="k-dot"></div>
        <span>{{ stateText }}</span>
      </div>

      <p v-if="err" class="k-err">{{ err }}</p>
      <p v-if="siteName" class="k-site">站点：{{ siteName }}</p>

      <button v-if="state === 'fail'" class="k-retry" @click="boot">立即重试</button>

      <ul class="k-hint">
        <li>展示令牌由管理员在「站点设置 → 大屏展示令牌」生成</li>
        <li>终端地址：http://平台IP:3000/#/kiosk?t=令牌</li>
        <li>令牌无效或已吊销时，本页每 15 秒自动重试</li>
      </ul>
    </div>
  </div>
</template>

<script setup>
import { ref, onMounted, onUnmounted } from 'vue'
import { useRoute, useRouter } from 'vue-router'
import api from '../api'
import { useAuthStore } from '../stores/auth'

const route = useRoute()
const router = useRouter()
const auth = useAuthStore()
const state = ref('loading') // loading | ok | fail
const err = ref('')
const siteName = ref('')
let timer = null

const stateText = () => ({ loading: '正在验证展示令牌…', ok: '连接成功，正在进入大屏…', fail: '无法连接展示服务' }[state.value])

async function boot() {
  if (timer) { clearTimeout(timer); timer = null }
  const token = (route.query.t || localStorage.getItem('dcim_display_token') || '').toString().trim()
  if (!token) {
    state.value = 'fail'
    err.value = '未提供展示令牌（URL 缺少 ?t= 参数）'
    return
  }
  state.value = 'loading'
  err.value = ''
  try {
    const res = await api.post('/display/session', { token })
    if (!res || res.code !== 0) throw new Error((res && res.msg) || '令牌校验失败')
    const d = res.data
    localStorage.setItem('dcim_token', d.token)
    localStorage.setItem('dcim_user', JSON.stringify(d.user))
    localStorage.setItem('dcim_site_ids', JSON.stringify(d.site_ids || []))
    localStorage.setItem('dcim_display_token', token)
    localStorage.setItem('dcim_kiosk', '1')
    // 同步 Pinia 状态，否则路由守卫读到的仍是空 token（同页写入 localStorage 不会自动刷新 store）
    auth.token = d.token
    auth.user = d.user
    auth.site_ids = d.site_ids || []
    siteName.value = d.site ? d.site.name : ''
    state.value = 'ok'
    setTimeout(() => router.replace({ path: '/big-screen', query: { kiosk: '1' } }), 300)
  } catch (e) {
    state.value = 'fail'
    err.value = (e && e.message) || '网络不可达'
    timer = setTimeout(boot, 15000)
  }
}

onMounted(boot)
onUnmounted(() => { if (timer) clearTimeout(timer) })
</script>

<style scoped>
.kiosk { min-height: 100vh; display: flex; align-items: center; justify-content: center; background: radial-gradient(1200px 600px at 50% 0%, #12203a 0%, #0a1120 55%, #070b14 100%); color: #e6edf7; font-family: 'Arial', 'Microsoft YaHei', sans-serif; }
.k-wrap { width: min(560px, 90vw); text-align: center; }
.k-brand { display: flex; align-items: center; justify-content: center; gap: 14px; margin-bottom: 26px; }
.k-mark { color: #36cfc9; display: flex; }
.k-brand h1 { font-size: 24px; margin: 0; letter-spacing: 2px; font-weight: 600; }
.k-sub { margin: 4px 0 0; font-size: 12px; color: #7f8ea6; letter-spacing: 1px; }
.k-state { display: inline-flex; align-items: center; gap: 9px; padding: 9px 18px; border: 1px solid #1e2b42; border-radius: 22px; font-size: 13px; color: #a9b8cc; background: rgba(20, 32, 52, .6); }
.k-dot { width: 8px; height: 8px; border-radius: 50%; background: #36cfc9; box-shadow: 0 0 10px #36cfc9; }
.k-state.fail .k-dot { background: #f56c6c; box-shadow: 0 0 10px #f56c6c; }
.k-state.ok .k-dot { background: #67c23a; box-shadow: 0 0 10px #67c23a; }
.k-err { color: #f0a0a0; font-size: 13px; margin: 16px 0 0; }
.k-site { color: #7f8ea6; font-size: 13px; }
.k-retry { margin-top: 10px; background: transparent; color: #36cfc9; border: 1px solid #2c4a6b; border-radius: 6px; padding: 8px 22px; font-size: 13px; cursor: pointer; }
.k-retry:hover { border-color: #36cfc9; }
.k-hint { list-style: none; padding: 0; margin: 34px 0 0; font-size: 11.5px; color: #5c6b82; line-height: 2; }
</style>
