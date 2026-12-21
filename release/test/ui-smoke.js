// Headless-browser smoke test of the CasaOS UI against a live machine.
//   BASE=http://<ip> CASA_USER=... CASA_PASS=... [EXPECT_TOKEN_WS=1] node ui-smoke.js
// Logs in through the real login form, then checks that the message-bus Socket.IO connection carries the
// access token (?token=...), receives live events, and that a tokenless connection is refused.
// Tokens are never printed.
const { chromium } = require('playwright')

const base = process.env.BASE
const user = process.env.CASA_USER
const pass = process.env.CASA_PASS
const results = []
const check = (name, ok, extra = '') => {
	results.push(ok)
	console.log(`${ok ? 'PASS' : 'FAIL'} ${name}${extra ? ' :: ' + extra : ''}`)
}
const redact = (u) => u.replace(/token=[^&]+/g, 'token=<redacted>')

;(async () => {
	const browser = await chromium.launch()
	const page = await browser.newPage()
	const consoleErrors = []
	const sockUrls = []
	const frames = []
	page.on('console', (m) => m.type() === 'error' && consoleErrors.push(redact(m.text())))
	page.on('pageerror', (e) => consoleErrors.push('pageerror: ' + redact(e.message)))
	page.on('request', (r) => r.url().includes('message_bus/socket.io') && sockUrls.push(r.url()))
	page.on('websocket', (ws) => {
		if (!ws.url().includes('message_bus')) return
		sockUrls.push('WS ' + ws.url())
		ws.on('framereceived', (f) => frames.push(String(f.payload).slice(0, 60).replace(/token=[^&]+/g, 'token=<redacted>')))
	})

	await page.goto(base + '/', { waitUntil: 'networkidle' })
	const scripts = await page.$$eval('script[src]', (s) => s.map((x) => x.getAttribute('src')))
	console.log('INFO bundles: ' + scripts.filter((s) => s.startsWith('/app.')).join(','))
	const pwInput = page.locator('input[type=password]').first()
	await pwInput.waitFor({ timeout: 20000 })
	check('login page loads', true)
	check('no socket connection before login (no token yet)', sockUrls.length === 0, `${sockUrls.length} requests`)

	await page.locator('input:not([type=password])').first().fill(user)
	await pwInput.fill(pass)
	await page.keyboard.press('Enter')
	await page.waitForFunction(() => !!localStorage.getItem('access_token'), null, { timeout: 30000 })
	check('login succeeded (access_token stored)', true)
	await page.waitForTimeout(8000)

	const bodyText = await page.evaluate(() => document.body.innerText.length)
	check('dashboard rendered', bodyText > 20 && !(await page.locator('input[type=password]').count()), `${bodyText} chars of text`)

	const ws = sockUrls.filter((u) => u.startsWith('WS ') || u.includes('transport=websocket'))
	check('socket.io connects to /v2/message_bus/socket.io/', sockUrls.length > 0, sockUrls.slice(0, 3).map(redact).join(' | '))
	check('socket.io URLs carry ?token=', sockUrls.length > 0 && sockUrls.every((u) => /[?&]token=[^&]+/.test(u)))
	check('a WebSocket was established', ws.length > 0)
	await page.waitForTimeout(12000)
	const live = frames.filter((f) => /^4[0-9]/.test(f))
	check('frames received over the socket', frames.length > 0, `${frames.length} frames, first: ${frames[0] || ''}`)
	check('live socket.io event (42[...]) received', frames.some((f) => f.startsWith('42')), `${live.length} event frames`)
	const socketErrors = consoleErrors.filter((e) => /socket|websocket|message_bus/i.test(e))
	check('no console errors about the socket', socketErrors.length === 0, socketErrors.slice(0, 3).join(' | '))
	if (consoleErrors.length) console.log('INFO other console errors: ' + consoleErrors.slice(0, 5).map((e) => e.split('\n')[0].slice(0, 160)).join(' | '))

	// Tokenless attempts from inside the browser must be refused.
	const poll = await page.evaluate(async () => (await fetch('/v2/message_bus/socket.io/?EIO=3&transport=polling')).status)
	check('tokenless Socket.IO polling request refused', poll === 401, `HTTP ${poll}`)
	const wsOpened = await page.evaluate(
		() =>
			new Promise((res) => {
				const w = new WebSocket(`ws://${location.host}/v2/message_bus/socket.io/?EIO=3&transport=websocket`)
				w.onopen = () => res('open')
				w.onerror = () => res('refused')
				setTimeout(() => res('timeout'), 8000)
			})
	)
	check('tokenless WebSocket upgrade refused', wsOpened === 'refused', wsOpened)
	const withToken = await page.evaluate(
		() =>
			new Promise((res) => {
				const t = localStorage.getItem('access_token')
				const w = new WebSocket(`ws://${location.host}/v2/message_bus/socket.io/?EIO=3&transport=websocket&token=${encodeURIComponent(t)}`)
				w.onopen = () => (res('open'), w.close())
				w.onerror = () => res('refused')
				setTimeout(() => res('timeout'), 8000)
			})
	)
	check('WebSocket upgrade WITH token accepted', withToken === 'open', withToken)

	await browser.close()
	process.exit(results.every(Boolean) ? 0 : 1)
})().catch((e) => {
	console.error('ERROR ' + e.message)
	process.exit(2)
})
