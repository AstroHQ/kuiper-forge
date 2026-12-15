// Area charts for the fleet pages: runner activity, the CI timings and host resources. The LiveView puts
// {times, bucket_ms, unit, series} in data-chart (an escaped attribute). Charts that share a data-group
// show the same moment together, by pointer, touch or the arrow keys.
import Chart from "../vendor/chart.umd.min.js"

const GRID = "#343841"
const TEXT = "#959daa"

const dur = ms => {
  if (ms == null) return "—"
  const s = Math.round(ms / 1000)
  if (ms < 1000) return `${Math.round(ms)}ms`
  if (s < 60) return `${s}s`
  if (s < 3600) return `${Math.floor(s / 60)}m ${s % 60}s`
  return `${Math.floor(s / 3600)}h ${Math.floor((s % 3600) / 60)}m`
}

// axis ticks: whole units only, so the two or three labels stay short
const durTick = ms => {
  const s = ms / 1000
  if (s === 0) return "0"
  if (s < 60) return `${+s.toFixed(1)}s`
  if (s < 3600) return `${+(s / 60).toFixed(1)}m`
  return `${+(s / 3600).toFixed(1)}h`
}

const pad = n => String(n).padStart(2, "0")
const clock = t => { const d = new Date(t); return `${pad(d.getHours())}:${pad(d.getMinutes())}` }
const day = t => new Date(t).toLocaleDateString(undefined, {month: "short", day: "numeric"})

const withAlpha = (hex, alpha) => {
  const n = parseInt(hex.slice(1), 16)
  return `rgba(${n >> 16}, ${(n >> 8) & 255}, ${n & 255}, ${alpha})`
}

// dashed line at the inspected moment
const probe = {
  id: "probe",
  afterDatasetsDraw(chart) {
    const active = chart.tooltip?.getActiveElements?.() || []
    if (!active.length) return
    const {ctx, chartArea: {top, bottom}} = chart
    const x = active[0].element.x
    ctx.save()
    ctx.setLineDash([3, 3])
    ctx.strokeStyle = "#b1b8c1"
    ctx.lineWidth = 1
    ctx.beginPath()
    ctx.moveTo(x, top)
    ctx.lineTo(x, bottom)
    ctx.stroke()
    ctx.restore()
  },
}

const groups = new Map()

function show(chart, index) {
  if (index == null || index < 0 || index >= chart.data.labels.length) return clear(chart)
  const active = chart.data.datasets
    .map((ds, datasetIndex) => ({datasetIndex, index}))
    .filter(a => chart.data.datasets[a.datasetIndex].data[index] != null)
  const meta = chart.getDatasetMeta(0).data[index]
  chart.setActiveElements(active)
  chart.tooltip.setActiveElements(active, {x: meta ? meta.x : 0, y: 0})
  chart.update("none")
}

function clear(chart) {
  chart.setActiveElements([])
  chart.tooltip.setActiveElements([], {x: 0, y: 0})
  chart.update("none")
}

function build(hook, data) {
  const el = hook.el
  const family = getComputedStyle(el).fontFamily
  const long = data.times[data.times.length - 1] - data.times[0] > 36 * 3600 * 1000
  const stamp = t => long ? `${day(t)} ${clock(t)}` : clock(t)
  const pct = data.unit === "pct"
  const value = v => data.unit === "ms" ? dur(v) : pct ? `${Math.round(v)}%` : String(v)
  const peers = () => [...(groups.get(el.dataset.group) || [])].filter(h => h !== hook && h.chart)

  const datasets = data.series.map((s, i) => {
    const last = s.data.reduce((at, v, k) => v == null ? at : k, -1)
    return {
      label: s.label,
      data: s.data,
      borderColor: s.color,
      borderWidth: 2,
      tension: 0,
      spanGaps: false,
      pointRadius: s.data.map((_, k) => k === last ? 2.5 : 0),
      pointBackgroundColor: s.color,
      pointHoverRadius: 4,
      pointHitRadius: 10,
      fill: i === 0 ? "origin" : false,
      backgroundColor: ctx => {
        const area = ctx.chart.chartArea
        if (!area) return "transparent"
        const g = ctx.chart.ctx.createLinearGradient(0, area.top, 0, area.bottom)
        g.addColorStop(0, withAlpha(s.color, 0.29))
        g.addColorStop(1, withAlpha(s.color, 0.015))
        return g
      },
    }
  })

  const chart = new Chart(el.querySelector("canvas"), {
    type: "line",
    data: {labels: data.times, datasets},
    plugins: [probe],
    options: {
      animation: false,
      maintainAspectRatio: false,
      interaction: {mode: "index", intersect: false},
      font: {family},
      layout: {padding: {top: 6, right: 4}},
      onResize: (c, size) => { fit(c, size.width, data.ticks || 5) },
      onHover: (_event, active) => {
        const index = active.length ? active[0].index : null
        hook.index = index
        peers().forEach(h => show(h.chart, index))
      },
      plugins: {
        legend: {display: false},
        tooltip: {
          backgroundColor: "#242932", borderColor: "#434852", borderWidth: 1, cornerRadius: 7, padding: 9,
          titleColor: "#bdc5d2", titleFont: {family, size: 12, weight: "normal"},
          bodyColor: "#fff", bodyFont: {family, size: 13, weight: "bold"},
          displayColors: data.series.length > 1, boxWidth: 7, boxHeight: 7, usePointStyle: true,
          callbacks: {
            title: items => {
              const t = data.times[items[0].dataIndex]
              return data.bucket_ms ? `${stamp(t)} to ${stamp(t + data.bucket_ms)}` : stamp(t)
            },
            label: c => data.series.length > 1 ? ` ${value(c.parsed.y)} ${c.dataset.label.toLowerCase()}` : value(c.parsed.y),
          },
        },
      },
      scales: {
        x: {
          grid: {display: false}, border: {display: false},
          ticks: {
            color: TEXT, font: {family, size: 12}, maxRotation: 0, autoSkip: true, maxTicksLimit: data.ticks || 5,
            callback(v, i, ticks) {
              if (!data.bucket_ms && i === ticks.length - 1) return "Now"
              const t = data.times[v]
              return long ? day(t) : clock(t)
            },
          },
        },
        y: {
          beginAtZero: true, border: {display: false, dash: [3, 4]},
          grid: {color: GRID, drawTicks: false},

          // a share is always drawn against the whole, so a host near idle doesn't look busy
          ...(pct ? {min: 0, max: 100} : {}),
          ticks: {
            color: TEXT, font: {family, size: 12}, padding: 8, maxTicksLimit: data.unit === "ms" ? 3 : 5,
            precision: 0, ...(pct ? {stepSize: 50} : {}),
            callback: v => data.unit === "ms" ? durTick(v) : pct ? (v === 100 ? "100%" : v === 0 ? "0" : "") : v,
          },
        },
      },
    },
  })

  if (fit(chart, el.clientWidth, data.ticks || 5)) chart.update()
  return chart
}

// a narrow chart sits beside its number, so it drops the y labels and keeps only the ends of the x axis
const NARROW = 240

function fit(chart, width, ticks) {
  const narrow = width < NARROW
  const {x, y} = chart.options.scales
  if (y.ticks.display === !narrow) return false
  y.ticks.display = !narrow
  x.ticks.maxTicksLimit = narrow ? 2 : ticks
  return true
}

export const Spark = {
  mounted() {
    const group = this.el.dataset.group
    if (!groups.has(group)) groups.set(group, new Set())
    groups.get(group).add(this)
    this.render()

    const all = () => [...(groups.get(group) || [])].filter(h => h.chart)
    const move = index => { this.index = index; all().forEach(h => show(h.chart, index)) }
    const hide = () => { this.index = null; all().forEach(h => clear(h.chart)) }
    const count = () => this.chart.data.labels.length

    this.el.addEventListener("mouseleave", hide)
    this.el.addEventListener("blur", hide)
    this.el.addEventListener("focus", () => { if (this.index == null) move(count() - 1) })
    this.el.addEventListener("keydown", e => {
      if (e.key === "Escape") return hide()
      if (e.key !== "ArrowLeft" && e.key !== "ArrowRight") return
      e.preventDefault()
      const at = this.index ?? count() - 1
      move(Math.max(0, Math.min(count() - 1, at + (e.key === "ArrowRight" ? 1 : -1))))
    })
  },
  // data-* attributes still change under phx-update="ignore"
  updated() { this.render() },
  render() {
    if (this.el.dataset.chart === this.drawn) return
    this.drawn = this.el.dataset.chart
    if (this.chart) this.chart.destroy()
    this.chart = build(this, JSON.parse(this.drawn))
    this.index = null
  },
  destroyed() {
    groups.get(this.el.dataset.group)?.delete(this)
    if (this.chart) this.chart.destroy()
  },
}
