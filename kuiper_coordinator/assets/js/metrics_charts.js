// Charts for the admin metrics and errors pages. The LiveView puts the series in data-charts (an
// escaped attribute, so hostnames can't break out of it); the element is phx-update="ignore", and
// the metrics page puts the range in its id, so a range change remounts it and the charts are rebuilt here.
import Chart from "../vendor/chart.umd.min.js"

// Chart.js parses colors for hover shades and doesn't know oklch, so theme colors go through a
// canvas to come out as rgb
const probe = document.createElement("canvas").getContext("2d", {willReadFrequently: true})
const rgb = value => {
  probe.clearRect(0, 0, 1, 1)
  probe.fillStyle = value
  probe.fillRect(0, 0, 1, 1)
  const [r, g, b, a] = probe.getImageData(0, 0, 1, 1).data
  return `rgba(${r}, ${g}, ${b}, ${(a / 255).toFixed(3)})`
}
const cssVar = (el, name, fallback) =>
  rgb(getComputedStyle(el).getPropertyValue(name).trim() || fallback)

// the forge theme's chart colors (assets/css/forge.css has the rest of the palette)
const SERIES = ["#ff8953", "#84b9ff", "#63d6b0", "#f6ba60", "#c792ea", "#ff7eb6", "#a2a9b5", "#ff8179"]
const STEPS_SERIES = ["#84b9ff", "#ff8953", "#63d6b0", "#f6ba60", "#c792ea", "#a2a9b5"]
const STATUS = {good: "#61d6a0", warning: "#f6ba60", critical: "#ff8179"}
const KINDS = {runner_failed: "#ff8179", runner_lost: "#f6ba60", command_failed: "#c792ea", command_rejected: "#88bcfa"}

const dur = s => {
  if (s == null) return "-"
  if (s < 60) return `${+s.toFixed(1)}s`
  if (s < 3600) return `${Math.floor(s / 60)}m ${Math.round(s % 60)}s`
  return `${Math.floor(s / 3600)}h ${Math.round((s % 3600) / 60)}m`
}
const durTick = s => {
  if (s < 60) return `${s}s`
  if (s < 3600) return s % 60 ? `${Math.floor(s / 60)}m ${s % 60}s` : `${s / 60}m`
  return s % 3600 ? `${Math.floor(s / 3600)}h ${(s % 3600) / 60}m` : `${s / 3600}h`
}
// ticks step by round durations (Chart.js would pick round numbers of seconds)
const STEPS = [1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200, 14400, 28800]
const durSteps = {
  afterDataLimits: scale => {
    const step = STEPS.find(x => scale.max / x <= 6) ?? STEPS[STEPS.length - 1]
    scale.min = 0
    scale.max = Math.max(step, Math.ceil(scale.max / step) * step)
    scale.durStep = step
  },
  afterBuildTicks: scale => {
    scale.ticks = []
    for (let v = 0; v <= scale.max; v += scale.durStep) scale.ticks.push({value: v})
  },
}

function build(el, data) {
  const series = SERIES
  const surface = cssVar(el, "--color-base-100", "#151c23")
  const text = cssVar(el, "--color-secondary", "#9aafbe")
  const grid = "rgba(43, 53, 62, 0.7)"

  Chart.defaults.font.family = getComputedStyle(el).fontFamily
  Chart.defaults.font.size = 11
  Chart.defaults.color = text
  Chart.defaults.borderColor = grid

  // the charts are rebuilt on every data change, so an entry animation would replay each time
  Chart.defaults.animation = false

  const legend = {position: "bottom", labels: {boxWidth: 9, boxHeight: 9, useBorderRadius: true, borderRadius: 2}}
  const topLegend = {...legend, position: "top", align: "end"}
  const lineLegend = {position: "bottom", align: "start", labels: {boxWidth: 12, boxHeight: 2}}
  const axis = {grid: {color: grid, drawTicks: false}, border: {display: false}, ticks: {padding: 6}}
  const timeAxis = {...axis, grid: {display: false}, ticks: {...axis.ticks, maxRotation: 0, autoSkipPadding: 16}}
  const durAxis = {...axis, ...durSteps, beginAtZero: true, ticks: {...axis.ticks, callback: durTick}}
  const durTooltip = {callbacks: {label: c => ` ${dur(c.parsed.y ?? c.parsed.x)}  ${c.dataset.label}`}}
  const crosshair = {mode: "index", intersect: false}
  const line = (label, values, color) => ({
    label, data: values, borderColor: color, backgroundColor: color, borderWidth: 2,
    pointRadius: 0, pointHoverRadius: 5, pointHitRadius: 12, spanGaps: true, tension: 0,
  })
  const canvas = name => el.querySelector(`canvas[data-chart="${name}"]`)
  const charts = []

  const outcomes = canvas("outcomes")
  if (outcomes) {
    const bar = (label, values, color) => ({
      label, data: values, backgroundColor: color, hoverBackgroundColor: color,
      borderColor: surface, borderWidth: {top: 1}, borderSkipped: "bottom", borderRadius: 1,
      categoryPercentage: 0.96, barPercentage: 1,
    })
    charts.push(new Chart(outcomes, {
      type: "bar",
      data: {
        labels: data.buckets,
        datasets: [
          bar("Completed", data.outcomes.completed, STATUS.good),
          bar("Failed or lost", data.outcomes.failed, STATUS.critical),
          bar("Rejected (agent full)", data.outcomes.rejected, STATUS.warning),
          bar("Stopped by us", data.outcomes.other, "rgba(128, 128, 128, 0.6)"),
        ],
      },
      options: {
        maintainAspectRatio: false, interaction: crosshair, plugins: {legend: topLegend},
        scales: {x: {...timeAxis, stacked: true}, y: {...axis, stacked: true, beginAtZero: true, ticks: {...axis.ticks, precision: 0}}},
      },
    }))
  }

  const errors = canvas("errors")
  if (errors) {
    charts.push(new Chart(errors, {
      type: "bar",
      data: {
        labels: data.errors.buckets,
        datasets: data.errors.series.map(s => ({
          label: s.label, data: s.data, backgroundColor: KINDS[s.kind] || "#9fb4c7",
          hoverBackgroundColor: KINDS[s.kind] || "#9fb4c7",
          borderColor: surface, borderWidth: {top: 1}, borderSkipped: "bottom", borderRadius: 1,
        })),
      },
      options: {
        maintainAspectRatio: false, interaction: crosshair, plugins: {legend: {...legend, align: "start"}},
        scales: {
          x: {...timeAxis, stacked: true},
          y: {...axis, stacked: true, beginAtZero: true, ticks: {...axis.ticks, precision: 0}},
        },
      },
    }))
  }

  const provision = canvas("provision")
  if (provision) {
    // color follows the agent, not its rank, so another range doesn't repaint the ones that stay
    const order = data.provision.map(s => s.label).sort()
    charts.push(new Chart(provision, {
      type: "line",
      data: {labels: data.buckets, datasets: data.provision.map(s => line(s.label, s.data, series[order.indexOf(s.label) % series.length]))},
      options: {maintainAspectRatio: false, interaction: crosshair, plugins: {legend: lineLegend, tooltip: durTooltip}, scales: {x: timeAxis, y: durAxis}},
    }))
  }

  const phases = canvas("phases")
  if (phases) {
    const step = (label, values, color) => ({
      label, data: values, backgroundColor: color, hoverBackgroundColor: color,
      borderColor: surface, borderWidth: {right: 2}, borderSkipped: "left", maxBarThickness: 20,
    })
    charts.push(new Chart(phases, {
      type: "bar",
      data: {labels: data.phases.agents, datasets: data.phases.steps.map((s, i) => step(s.label, s.data, STEPS_SERIES[i % STEPS_SERIES.length]))},
      options: {
        indexAxis: "y", maintainAspectRatio: false,
        plugins: {legend, tooltip: {callbacks: {label: c => ` ${dur(c.parsed.x)}  ${c.dataset.label}`}}},
        scales: {x: {...durAxis, stacked: true}, y: {...axis, stacked: true, grid: {display: false}}},
      },
    }))
  }

  const wait = canvas("wait")
  if (wait) {
    charts.push(new Chart(wait, {
      type: "line",
      data: {labels: data.buckets, datasets: [line("p50", data.wait_p50, series[2]), line("p95", data.wait_p95, series[0])]},
      options: {maintainAspectRatio: false, interaction: crosshair, plugins: {legend: lineLegend, tooltip: durTooltip}, scales: {x: timeAxis, y: durAxis}},
    }))
  }
  return charts
}

export const MetricsCharts = {
  mounted() { this.render() },
  // data-* attributes still change under phx-update="ignore"
  updated() { this.render() },
  render() {
    if (this.el.dataset.charts === this.drawn) return
    this.drawn = this.el.dataset.charts;
    (this.charts || []).forEach(c => c.destroy())
    this.charts = build(this.el, JSON.parse(this.drawn))
  },
  destroyed() { (this.charts || []).forEach(c => c.destroy()) },
}
