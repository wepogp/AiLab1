local Players = game:GetService("Players")
local player = Players.LocalPlayer

local gui = Instance.new("ScreenGui")
gui.Name = "BasicGUI"
gui.ResetOnSpawn = false
gui.Parent = player:WaitForChild("PlayerGui")

-- Главное окно
local main = Instance.new("Frame")
main.Name = "Main"
main.Size = UDim2.new(0, 400, 0, 280)
main.Position = UDim2.new(0.5, -200, 0.5, -140)
main.BackgroundColor3 = Color3.fromRGB(30, 30, 35)
main.BorderSizePixel = 0
main.Parent = gui

local corner = Instance.new("UICorner")
corner.CornerRadius = UDim.new(0, 10)
corner.Parent = main

-- Верхняя панель
local top = Instance.new("Frame")
top.Size = UDim2.new(1, 0, 0, 35)
top.BackgroundColor3 = Color3.fromRGB(40, 40, 48)
top.BorderSizePixel = 0
top.Parent = main

local title = Instance.new("TextLabel")
title.Size = UDim2.new(1, -120, 1, 0)
title.Position = UDim2.new(0, 10, 0, 0)
title.BackgroundTransparency = 1
title.Text = "My GUI"
title.TextColor3 = Color3.new(1, 1, 1)
title.TextSize = 16
title.Font = Enum.Font.GothamBold
title.TextXAlignment = Enum.TextXAlignment.Left
title.Parent = top

-- Создание кнопок окна
local function makeButton(text, x, color)
    local button = Instance.new("TextButton")
    button.Size = UDim2.new(0, 38, 1, 0)
    button.Position = UDim2.new(1, x, 0, 0)
    button.AnchorPoint = Vector2.new(1, 0)
    button.BackgroundColor3 = color
    button.Text = text
    button.TextColor3 = Color3.new(1, 1, 1)
    button.TextSize = 19
    button.Font = Enum.Font.Gotham
    button.BorderSizePixel = 0
    button.Parent = top
    return button
end

local minimize = makeButton("−", -76, Color3.fromRGB(55, 55, 65))
local maximize = makeButton("□", -38, Color3.fromRGB(55, 55, 65))
local close = makeButton("×", 0, Color3.fromRGB(180, 55, 55))

-- Свернуть
local minimized = false
local oldSize = main.Size

minimize.MouseButton1Click:Connect(function()
    minimized = not minimized

    if minimized then
        oldSize = main.Size
        main.Size = UDim2.new(0, 400, 0, 35)
    else
        main.Size = oldSize
    end
end)

-- Развернуть / вернуть размер
local maximized = false

maximize.MouseButton1Click:Connect(function()
    maximized = not maximized

    if maximized then
        main.Size = UDim2.new(1, -40, 1, -40)
        main.Position = UDim2.new(0, 20, 0, 20)
    else
        main.Size = oldSize
        main.Position = UDim2.new(0.5, -200, 0.5, -140)
    end
end)

-- Закрыть
close.MouseButton1Click:Connect(function()
    gui:Destroy()
end)

-- Перетаскивание окна
local dragging = false
local dragStart
local startPos

top.InputBegan:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1 then
        dragging = true
        dragStart = input.Position
        startPos = main.Position
    end
end)

top.InputEnded:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1 then
        dragging = false
    end
end)

game:GetService("UserInputService").InputChanged:Connect(function(input)
    if dragging and input.UserInputType == Enum.UserInputType.MouseMovement then
        local delta = input.Position - dragStart
        main.Position = UDim2.new(
            startPos.X.Scale,
            startPos.X.Offset + delta.X,
            startPos.Y.Scale,
            startPos.Y.Offset + delta.Y
        )
    end
end)

-- Пример кнопки внутри GUI
local testButton = Instance.new("TextButton")
testButton.Size = UDim2.new(0, 160, 0, 40)
testButton.Position = UDim2.new(0, 20, 0, 60)
testButton.BackgroundColor3 = Color3.fromRGB(65, 100, 180)
testButton.Text = "Нажми меня"
testButton.TextColor3 = Color3.new(1, 1, 1)
testButton.TextSize = 14
testButton.Font = Enum.Font.GothamBold
testButton.Parent = main

testButton.MouseButton1Click:Connect(function()
    print("Кнопка нажата!")
end)
