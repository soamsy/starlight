defmodule StarlightBot.Schemacraft.Screens do
  use StarlightBot.Navigation.DSL

  screen :sc_final_battle_results, identity: :sc_final_battle_results
  screen :sc_reward_idego_replace_ego, identity: :sc_reward_idego_replace_ego
  screen :sc_reward_idego_replace_identity, identity: :sc_reward_idego_replace_identity
  screen :sc_reward_idego, identity: :sc_reward_idego
  screen :sc_reward_idego_team_overflow, identity: :sc_reward_idego_team_overflow, refines: :sc_reward_idego
  screen :sc_reward_elite_slivers, identity: :sc_reward_elite_slivers
  screen :sc_reward_elite, identity: :sc_reward_elite
  screen :sc_reward_pack_choice, identity: :sc_reward_pack_choice
  screen :sc_schema_clear_rewards_uptie, identity: :sc_schema_clear_rewards_uptie
  screen :sc_schema_clear_rewards_sinner_packs, identity: :sc_schema_clear_rewards_sinner_packs
  screen :sc_schema_clear_rewards, identity: :sc_schema_clear_rewards
  screen :sc_respite_uptie_selection, identity: :sc_respite_uptie_selection
  screen :sc_respite_universal_slivers, identity: :sc_respite_universal_slivers
  screen :sc_respite_exchanger, identity: :sc_respite_exchanger, refines: :sc_respite
  screen :sc_respite_unclaimed_rewards, identity: :sc_respite_unclaimed_rewards, refines: :sc_respite
  screen :sc_respite, identity: :sc_respite
  screen :sc_event, identity: :sc_event
  screen :sc_temptation_unclaimed_rewards, identity: :sc_temptation_unclaimed_rewards, refines: :sc_temptation
  screen :sc_temptation, identity: :sc_temptation
  screen :sc_team_select, identity: :sc_team_select
  screen :sc_battle_report, identity: :sc_battle_report
  screen :sc_battle, identity: :sc_battle
  screen :sc_starting_team, identity: :sc_starting_team
  screen :sc_graph_pause_and_exit, identity: :sc_graph_pause_and_exit, refines: :sc_graph do
    transition to: :sc_door, do: [click(:sc_graph_pause_and_exit_confirm)]
    transition to: :sc_graph, do: [key(:esc)]
  end

  screen :sc_graph, identity: :sc_graph do
    transition to: :sc_graph_pause_and_exit, do: [key(:esc)]
  end

  screen :sc_door, identity: :sc_door do
    transition to: :home_drive, do: [key(:esc)]
  end

  screen :sc_graph_team_loadout, identity: :sc_exit_available do
    transition to: :sc_graph, do: [key(:esc)]
  end
end
