// The workspaces overlay (JosephWeb.WorkspacesComponent). Like the
// widgets overlay, the server decides when it is open and it is only in
// the page while it is. This hook moves the focus to its title when it
// opens and gives it back when it closes, unless the user has put the
// focus somewhere else meanwhile: to the header's button, or on a phone,
// where that button is hidden and the overlay opens from the menu, to the
// menu button.
export const WorkspacesPanel = {
  mounted() {
    document.getElementById("workspaces-title")?.focus({preventScroll: true})
  },

  destroyed() {
    const active = document.activeElement
    const lost = !active || active === document.body || !active.isConnected
    if (!lost) return
    const target = [this.el.dataset.anchor, this.el.dataset.fallback]
      .map(id => id && document.getElementById(id))
      .find(element => element?.isConnected && element.getClientRects().length > 0)
    target?.focus({preventScroll: true})
  },
}
