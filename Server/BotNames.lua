-- WW2-era bot names, not tied to the bot's team. Each nationality keeps its own ranks and names together, so a name
-- never mixes them. Plain ASCII (the scoreboard font), at most 16 characters.

local BotNames = {}

local NATIONALITIES = {
    { -- British
        ranks = { "Pte.", "L/Cpl.", "Cpl.", "Sgt.", "Lt.", "Capt.", "Maj." },
        first = { "Arthur", "Albert", "Reginald", "Harold", "Frederick", "Walter", "Ernest", "Stanley", "Percy", "Leonard",
            "Cyril", "Herbert", "Sidney", "Alfred", "George", "Thomas" },
        surnames = { "Davies", "Whitaker", "Harris", "Clarke", "Hughes", "Fletcher", "Barnes", "Holloway", "Pickering",
            "Ashford", "Kemp", "Lovell", "Mercer", "Tanner", "Rowley", "Hartley", "Gibbs", "Turnbull" },
    },
    { -- American
        ranks = { "Pvt.", "PFC", "Cpl.", "Sgt.", "SSgt.", "Lt.", "Capt." },
        first = { "Jack", "Eddie", "Frank", "Joe", "Walt", "Bill", "Earl", "Clyde", "Lloyd", "Virgil", "Floyd", "Harold",
            "Ray", "Chester", "Dale", "Vernon" },
        surnames = { "Miller", "Kowalski", "Russo", "O'Brien", "Jenkins", "Dawson", "Malone", "Schultz", "Peterson",
            "Hayes", "Moreno", "Callahan", "Brooks", "Novak", "Duffy", "Whitman", "Sullivan", "Barker" },
    },
    { -- German
        ranks = { "Schutze", "Gefr.", "Uffz.", "Fw.", "Lt.", "Hptm.", "Oblt." },
        first = { "Heinrich", "Wilhelm", "Friedrich", "Karl", "Otto", "Ernst", "Hans", "Fritz", "Werner", "Kurt",
            "Helmut", "Gunther", "Josef", "Walter", "Rudolf", "Erich" },
        surnames = { "Becker", "Krause", "Hartmann", "Vogel", "Neumann", "Schreiber", "Lehmann", "Brandt", "Kessler",
            "Weber", "Fischer", "Hoffmann", "Wolff", "Richter", "Engel", "Bauer", "Keller", "Lange" },
    },
    { -- Soviet
        ranks = { "Ryadovoy", "Efr.", "Sgt.", "Starshina", "Lt.", "Kapitan", "Mayor" },
        first = { "Ivan", "Pyotr", "Nikolai", "Alexei", "Dmitri", "Mikhail", "Sergei", "Yuri", "Grigori", "Boris",
            "Vasily", "Anatoly", "Lyudmila", "Natalya", "Fyodor", "Pavel" },
        surnames = { "Volkov", "Morozov", "Kuznetsov", "Lebedev", "Sokolov", "Popov", "Pavlov", "Zaitsev", "Belov",
            "Gromov", "Orlov", "Fedorov", "Karpov", "Zhukov", "Antonov", "Titov", "Semenov", "Kozlov" },
    },
    { -- French
        ranks = { "Soldat", "Cpl.", "Sgt.", "Adj.", "Lt.", "Capt.", "Cdt." },
        first = { "Jean", "Pierre", "Marcel", "Andre", "Louis", "Rene", "Henri", "Lucien", "Gaston", "Emile", "Raymond",
            "Georges", "Paul", "Maurice", "Roger", "Claude" },
        surnames = { "Dubois", "Moreau", "Laurent", "Girard", "Mercier", "Blanchard", "Fournier", "Lefevre", "Chevalier",
            "Rousseau", "Gauthier", "Bonnet", "Perrin", "Faure", "Marchand", "Roux", "Lambert", "Duval" },
    },
    { -- Japanese
        ranks = { "Ittohei", "Jotohei", "Gocho", "Gunso", "Socho", "Shoi", "Chui" },
        first = { "Hiroshi", "Takeshi", "Kenji", "Saburo", "Ichiro", "Masao", "Isamu", "Yoshio", "Shigeru", "Tadashi",
            "Kazuo", "Haruo", "Minoru", "Akira", "Noboru", "Susumu" },
        surnames = { "Tanaka", "Sato", "Watanabe", "Kobayashi", "Yamamoto", "Nakamura", "Ishikawa", "Fujita", "Matsumoto",
            "Inoue", "Kimura", "Hayashi", "Ogawa", "Shimizu", "Mori", "Kato", "Ikeda", "Sasaki" },
    },
}

local function pick(list)
    return list[math.random(#list)]
end

-- A random WW2 name: a random nationality, then "Rank Surname" or "First Surname" (about half each). Names longer than
-- 16 characters fall back to the surname alone.
function BotNames.Generate()
    local nation = pick(NATIONALITIES)
    local surname = pick(nation.surnames)
    local head = math.random(0, 1) == 1 and pick(nation.ranks) or pick(nation.first)
    local name = head .. " " .. surname
    return #name <= 16 and name or surname
end

return BotNames
